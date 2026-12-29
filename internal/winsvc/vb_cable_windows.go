// SPDX-License-Identifier: GPL-3.0-only
// OpenRemote original portions only. Copyright (c) 2026 pepedd864.
// See LICENSE and NOTICE (GPLv3 section 7(b) attribution). No warranty.
// Third-party materials retain their own licenses. See THIRD_PARTY.md.

package winsvc

import (
	"archive/zip"
	"bytes"
	"context"
	"errors"
	"fmt"
	"io"
	"os"
	"path/filepath"
	"runtime"
	"strings"
	"unsafe"

	"golang.org/x/sys/windows"
)

// The non-elevated process owns the download, user's proxy and file picker.
// The elevated copy receives only a ZIP, checks the bytes again, and extracts
// them under Program Files. No user-selected executable is ever launched.
func cablePackage(ctx context.Context, local string) ([]byte, error) {
	if local == "" {
		return downloadVBCable(ctx)
	}
	if !filepath.IsAbs(local) || len(filepath.VolumeName(local)) != 2 || !strings.EqualFold(filepath.Ext(local), ".zip") {
		return nil, componentFailure(micLocal, errors.New("select a local VB-CABLE ZIP"))
	}
	info, err := os.Lstat(local)
	if err != nil || !info.Mode().IsRegular() {
		return nil, componentFailure(micLocal, errors.New("VB-CABLE ZIP unavailable"))
	}
	file, err := os.Open(local)
	if err != nil {
		return nil, componentFailure(micLocal, err)
	}
	defer file.Close()
	data, err := verifiedCable(file)
	if err != nil && componentCode(err) != micPackage {
		return nil, componentFailure(micLocal, err)
	}
	return data, err
}

func installVBCable(ctx context.Context, local string, checkOnly bool) error {
	if err := checkCableArchitecture(); err != nil {
		return err
	}
	data, err := cablePackage(ctx, local)
	if err != nil {
		return err
	}
	fmt.Printf("verified %d %d\n", len(data), len(data))
	if checkOnly {
		return nil
	}
	exe, err := os.Executable()
	if err != nil {
		return err
	}
	dir, err := os.MkdirTemp("", "OpenRemote-Cable-")
	if err != nil {
		return componentFailure(micUnpack, err)
	}
	defer os.RemoveAll(dir)
	path := filepath.Join(dir, "VB-CABLE.zip")
	if err = os.WriteFile(path, data, 0600); err != nil {
		return componentFailure(micUnpack, err)
	}
	fmt.Println("install 0 0")
	status, err := runElevated(exe, "service microphone-setup "+windows.EscapeArg(path), filepath.Dir(exe))
	if err != nil {
		return fmt.Errorf("launch VB-CABLE setup: %w", err)
	}
	if status != 0 {
		if status == 11 || status == 12 || status == componentRestart || (status >= micPackage && status <= micLocal) {
			return componentFailure(int(status), fmt.Errorf("VB-CABLE installer stage returned %d", status))
		}
		return componentFailure(micSetup, fmt.Errorf("VB-CABLE installation exited with code %d", status))
	}
	return nil
}

func checkCableArchitecture() error {
	var process, native uint16
	if windows.IsWow64Process2(windows.CurrentProcess(), &process, &native) == nil && native != 0x8664 && native != 0xaa64 && native != 0x014c {
		return componentFailure(componentArch, errors.New("unsupported VB-CABLE architecture"))
	}
	return nil
}

func runCablePackage(ctx context.Context, path string) error {
	if !windows.GetCurrentProcessToken().IsElevated() {
		return windows.ERROR_ACCESS_DENIED
	}
	if path == "" {
		return componentFailure(micLocal, errors.New("missing staged package"))
	}
	data, err := cablePackage(ctx, path)
	if err != nil {
		return err
	}
	if err := extractAndRunCable(ctx, data, openVBCableSetup); err != nil {
		if componentCode(err) != 1 || errors.Is(err, windows.ERROR_CANCELLED) || errors.Is(err, os.ErrPermission) {
			return err
		}
		return componentFailure(micUnpack, err)
	}
	return nil
}

func extractAndRunCable(ctx context.Context, data []byte, run func(string, string) error) error {
	pack, err := zip.NewReader(bytes.NewReader(data), int64(len(data)))
	if err != nil {
		return err
	}
	pf, err := ProgramFiles()
	if err != nil {
		return err
	}
	if err = Protected(pf); err != nil {
		return err
	}
	dir, err := os.MkdirTemp(pf, "OpenRemote-VBCable-")
	if err != nil {
		return err
	}
	defer os.RemoveAll(dir)
	if err = Protected(dir); err != nil {
		return err
	}
	for _, file := range pack.File {
		if !filepath.IsLocal(file.Name) || filepath.Base(file.Name) != file.Name || !file.Mode().IsRegular() {
			return fmt.Errorf("unexpected file in VB-CABLE package: %q", file.Name)
		}
		contents, err := file.Open()
		if err != nil {
			return err
		}
		out, err := os.OpenFile(filepath.Join(dir, file.Name), os.O_WRONLY|os.O_CREATE|os.O_EXCL, 0600)
		if err != nil {
			contents.Close()
			return err
		}
		_, err = io.Copy(out, contents)
		contents.Close()
		closeErr := out.Close()
		if err != nil {
			return err
		}
		if closeErr != nil {
			return closeErr
		}
	}
	if err := ctx.Err(); err != nil {
		return err
	}
	installer := "VBCABLE_Setup_x64.exe"
	if runtime.GOARCH == "386" {
		installer = "VBCABLE_Setup.exe"
	}
	return run(dir, installer)
}

// Layout of SHELLEXECUTEINFOW for the elevated helper and verified vendor setup.
type shellExecuteInfo struct {
	size, mask                        uint32
	window                            windows.Handle
	verb, file, parameters, directory *uint16
	show                              int32
	instance                          windows.Handle
	idList                            uintptr
	class                             *uint16
	key                               windows.Handle
	hotkey                            uint32
	icon, process                     windows.Handle
}

func openVBCableSetup(dir, installer string) error {
	exitCode, err := runElevated(filepath.Join(dir, installer), "", dir)
	if err != nil {
		return fmt.Errorf("VB-CABLE Setup: %w", err)
	}
	if exitCode != 0 {
		if exitCode == uint32(windows.ERROR_SUCCESS_REBOOT_REQUIRED) || exitCode == uint32(windows.ERROR_SUCCESS_REBOOT_INITIATED) {
			return componentFailure(componentRestart, errors.New("restart Windows to finish VB-CABLE setup"))
		}
		if exitCode == uint32(windows.ERROR_CANCELLED) {
			return windows.ERROR_CANCELLED
		}
		return componentFailure(micSetup, fmt.Errorf("VB-CABLE Setup exited with code %d", exitCode))
	}
	return nil
}

// runElevated asks Windows to run a program as administrator, waits for it
// and returns its exit code.
func runElevated(path, args, dir string) (uint32, error) {
	file, err := windows.UTF16PtrFromString(path)
	if err != nil {
		return 0, err
	}
	workingDir, err := windows.UTF16PtrFromString(dir)
	if err != nil {
		return 0, err
	}
	verb, _ := windows.UTF16PtrFromString("runas")
	info := shellExecuteInfo{mask: 0x40 | 0x100, verb: verb, file: file, directory: workingDir, show: 1}
	if args != "" {
		if info.parameters, err = windows.UTF16PtrFromString(args); err != nil {
			return 0, err
		}
	}
	info.size = uint32(unsafe.Sizeof(info))
	runtime.LockOSThread()
	defer runtime.UnlockOSThread()
	ole := windows.NewLazySystemDLL("ole32.dll")
	initialized, _, _ := ole.NewProc("CoInitializeEx").Call(0, 2) // STA
	if int32(initialized) >= 0 {
		defer ole.NewProc("CoUninitialize").Call()
	}
	opened, _, err := windows.NewLazySystemDLL("shell32.dll").NewProc("ShellExecuteExW").Call(uintptr(unsafe.Pointer(&info)))
	if opened == 0 {
		return 0, fmt.Errorf("open: %w", err)
	}
	if info.process == 0 {
		return 0, fmt.Errorf("no process handle")
	}
	defer windows.CloseHandle(info.process)
	if _, err := windows.WaitForSingleObject(info.process, windows.INFINITE); err != nil {
		return 0, err
	}
	var exitCode uint32
	err = windows.GetExitCodeProcess(info.process, &exitCode)
	return exitCode, err
}
