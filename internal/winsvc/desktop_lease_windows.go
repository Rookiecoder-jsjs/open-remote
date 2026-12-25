// SPDX-License-Identifier: GPL-3.0-only
// OpenRemote original portions only. Copyright (c) 2026 pepedd864.
// See LICENSE and NOTICE (GPLv3 section 7(b) attribution). No warranty.
// Third-party materials retain their own licenses. See THIRD_PARTY.md.

package winsvc

import (
	"context"
	"crypto/rand"
	"encoding/hex"
	"encoding/json"
	"time"
	"unsafe"

	"golang.org/x/sys/windows"
	"golang.org/x/sys/windows/svc/mgr"
)

// A separate, one-way role on the existing local endpoint. This connection
// can only report one accepted session. It can never request a helper, SAS,
// or display changes. The parent is obtained from the pinned OS process.
type witness struct {
	desktopLease
	process windows.Handle // borrowed until revoke, under broker.mu
	revoked windows.Handle // SYSTEM-only, manual reset
}

func (w *witness) live(now time.Time) bool {
	return w != nil && w.active(now) && alive(w.process)
}

func eventName(id string) string { return "Global\\OpenRemote-Desktop-" + id }

func (b *broker) attest(ctx context.Context, client caller, pipe windows.Handle, line []byte) {
	var report struct{ Approval DesktopApproval }
	var info windows.PROCESS_BASIC_INFORMATION
	if !client.worker || len(line) == 0 || len(line) > 512 || line[len(line)-1] != '\n' ||
		json.Unmarshal(line, &report) != nil || !report.Approval.valid() || !client.current() || ctx.Err() != nil ||
		windows.NtQueryInformationProcess(client.process, windows.ProcessBasicInformation, unsafe.Pointer(&info), uint32(unsafe.Sizeof(info)), nil) != nil || info.InheritedFromUniqueProcessId == 0 {
		return
	}
	var seed [16]byte
	rand.Read(seed[:])
	id := hex.EncodeToString(seed[:])
	sd, err := windows.SecurityDescriptorFromString("D:P(A;;GA;;;SY)")
	if err != nil {
		return
	}
	sa := windows.SecurityAttributes{Length: uint32(unsafe.Sizeof(windows.SecurityAttributes{})), SecurityDescriptor: sd}
	name, _ := windows.UTF16PtrFromString(eventName(id))
	revoked, err := windows.CreateEvent(&sa, 1, 0, name)
	if revoked != 0 {
		defer windows.CloseHandle(revoked)
	}
	if err != nil || revoked == 0 {
		return
	}
	w := &witness{desktopLease: desktopLease{worker: client.processID, parent: uint32(info.InheritedFromUniqueProcessId), scope: report.Approval, expires: time.Now().Add(openingWindow)}, process: client.process, revoked: revoked}
	b.mu.Lock()
	b.leases[id] = w
	b.mu.Unlock()
	defer func() {
		b.mu.Lock()
		w.revoke()
		delete(b.leases, id)
		windows.SetEvent(w.revoked)
		b.mu.Unlock()
	}()
	if !writeLease(pipe, []byte(id+"\n"), 1500) {
		return
	}
	// EOF, owner changes and service shutdown revoke immediately; a stalled
	// transport cannot extend the lease by merely keeping its handle open.
	for ctx.Err() == nil && client.current() && w.active(time.Now()) {
		var pulse [1]byte
		var done uint32
		n, err := pipeIO(pipe, 500, func(o *windows.Overlapped) error { return windows.ReadFile(pipe, pulse[:], &done, o) })
		if err == windows.ERROR_OPERATION_ABORTED {
			continue
		}
		if err != nil || n != 1 || pulse[0] != 1 {
			return
		}
		b.mu.Lock()
		ok := w.renew(time.Now())
		b.mu.Unlock()
		if !ok {
			return
		}
	}
}

func writeLease(pipe windows.Handle, data []byte, timeout uint32) bool {
	var done uint32
	n, err := pipeIO(pipe, timeout, func(o *windows.Overlapped) error { return windows.WriteFile(pipe, data, &done, o) })
	return err == nil && int(n) == len(data)
}

func servicePID() (uint32, bool) {
	scm, err := windows.OpenSCManager(nil, nil, windows.SC_MANAGER_CONNECT)
	if err != nil {
		return 0, false
	}
	defer windows.CloseServiceHandle(scm)
	name, _ := windows.UTF16PtrFromString(Name)
	h, err := windows.OpenService(scm, name, windows.SERVICE_QUERY_STATUS)
	if err != nil {
		return 0, false
	}
	svc := mgr.Service{Handle: h}
	defer svc.Close()
	state, err := svc.Query()
	if err != nil || state.State != windows.SERVICE_RUNNING && state.State != windows.SERVICE_START_PENDING {
		return 0, false
	}
	return state.ProcessId, state.State == windows.SERVICE_START_PENDING
}

// OpenDesktopLease runs in the transport. Only acquisition is retryable.
// A machine without a running service still has ordinary local capture.
func OpenDesktopLease(a DesktopApproval) DesktopLink {
	if !a.valid() {
		return DesktopLink{}
	}
	path, _ := windows.UTF16PtrFromString(PipeName)
	for attempt := 0; attempt <= 4; attempt++ {
		pid, starting := servicePID()
		if !starting {
			if pid == 0 {
				return DesktopLink{}
			}
			h, err := windows.CreateFile(path, windows.FILE_READ_DATA|windows.FILE_WRITE_DATA|windows.FILE_READ_ATTRIBUTES|windows.SYNCHRONIZE, 0, nil, windows.OPEN_EXISTING, windows.FILE_FLAG_OVERLAPPED|windows.SECURITY_SQOS_PRESENT|windows.SECURITY_ANONYMOUS, 0)
			if err == nil {
				return bindDesktop(h, pid, a)
			}
			if err != windows.ERROR_PIPE_BUSY && err != windows.ERROR_FILE_NOT_FOUND {
				break
			}
		}
		if attempt < 4 {
			time.Sleep((75 * time.Millisecond) << attempt)
		}
	}
	return DesktopLink{}
}

func bindDesktop(h windows.Handle, pid uint32, a DesktopApproval) (link DesktopLink) {
	defer func() {
		if link.ID == "" {
			windows.CloseHandle(h)
		}
	}()
	var server uint32
	if windows.GetNamedPipeServerProcessId(h, &server) != nil || pid != server {
		return
	}
	if current, starting := servicePID(); starting || current != pid {
		return
	}
	data, _ := json.Marshal(struct{ Approval DesktopApproval }{a})
	if !writeLease(h, append(data, '\n'), 1000) {
		return
	}
	link.ID = readLeaseID(func(dst []byte, timeout uint32) (uint32, error) {
		var done uint32
		return pipeIO(h, timeout, func(o *windows.Overlapped) error { return windows.ReadFile(h, dst, &done, o) })
	})
	if link.ID == "" {
		return
	}
	link.close = func() { windows.CloseHandle(h) }
	link.pulse = func() bool { return writeLease(h, []byte{1}, 100) }
	return
}
