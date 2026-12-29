// SPDX-License-Identifier: GPL-3.0-only
// OpenRemote original portions only. Copyright (c) 2026 pepedd864.
// See LICENSE and NOTICE (GPLv3 section 7(b) attribution). No warranty.
// Third-party materials retain their own licenses. See THIRD_PARTY.md.

package winsvc

import (
	"bytes"
	"context"
	"errors"
	"fmt"
	"net/url"
	"time"
	"unsafe"

	"golang.org/x/sys/windows"
)

// Use the interactive user's automatic proxy configuration for this download
// only. No change to the LAN/helper proxy policy, no credential or TLS override.
var (
	winHTTP      = windows.NewLazySystemDLL("winhttp.dll")
	httpOpen     = winHTTP.NewProc("WinHttpOpen")
	httpConnect  = winHTTP.NewProc("WinHttpConnect")
	httpRequest  = winHTTP.NewProc("WinHttpOpenRequest")
	httpTimeouts = winHTTP.NewProc("WinHttpSetTimeouts")
	httpOption   = winHTTP.NewProc("WinHttpSetOption")
	httpSend     = winHTTP.NewProc("WinHttpSendRequest")
	httpReceive  = winHTTP.NewProc("WinHttpReceiveResponse")
	httpQuery    = winHTTP.NewProc("WinHttpQueryHeaders")
	httpRead     = winHTTP.NewProc("WinHttpReadData")
	httpClose    = winHTTP.NewProc("WinHttpCloseHandle")
)

func cableHTTPError(err error) error {
	code := micNetwork
	switch {
	case errors.Is(err, windows.Errno(12002)), errors.Is(err, context.DeadlineExceeded):
		code = micTimeout
	case errors.Is(err, windows.Errno(12175)), errors.Is(err, windows.Errno(12045)):
		code = micTLS
	case errors.Is(err, windows.Errno(12166)), errors.Is(err, windows.Errno(12167)), errors.Is(err, windows.Errno(12180)):
		code = micProxy
	}
	return componentFailure(code, fmt.Errorf("download VB-CABLE: %w", err))
}

func downloadVBCable(ctx context.Context) ([]byte, error) {
	ctx, cancel := context.WithTimeout(ctx, 180*time.Second)
	defer cancel()
	const automaticProxy = 4
	fmt.Println("download 0 0")
	session, _, err := httpOpen.Call(uintptr(unsafe.Pointer(wide("OpenRemote"))), automaticProxy, 0, 0, 0)
	if session == 0 {
		return nil, cableHTTPError(err)
	}
	defer httpClose.Call(session)
	if ok, _, err := httpTimeouts.Call(session, 10000, 15000, 15000, 25000); ok == 0 {
		return nil, cableHTTPError(err)
	}
	u, _ := url.Parse(vbCableURL)
	conn, _, err := httpConnect.Call(session, uintptr(unsafe.Pointer(wide(u.Hostname()))), 443, 0)
	if conn == 0 {
		return nil, cableHTTPError(err)
	}
	defer httpClose.Call(conn)
	const secure = 0x00800000
	req, _, err := httpRequest.Call(conn, 0, uintptr(unsafe.Pointer(wide(u.Path))), 0, 0, 0, secure)
	if req == 0 {
		return nil, cableHTTPError(err)
	}
	defer httpClose.Call(req)
	// Only accept HTTPS redirects (WINHTTP_OPTION_REDIRECT_POLICY).
	var policy uint32 = 1
	if ok, _, err := httpOption.Call(req, 88, uintptr(unsafe.Pointer(&policy)), 4); ok == 0 {
		return nil, cableHTTPError(err)
	}
	if ok, _, err := httpSend.Call(req, 0, 0, 0, 0, 0, 0); ok == 0 {
		return nil, cableHTTPError(err)
	}
	if ok, _, err := httpReceive.Call(req, 0); ok == 0 {
		return nil, cableHTTPError(err)
	}
	query := func(header uintptr) (uint32, error) {
		var value uint32
		size := uint32(4)
		const number = 0x20000000
		if ok, _, err := httpQuery.Call(req, header|number, 0, uintptr(unsafe.Pointer(&value)), uintptr(unsafe.Pointer(&size)), 0); ok == 0 {
			return 0, err
		}
		return value, nil
	}
	status, err := query(19) // WINHTTP_QUERY_STATUS_CODE
	if err != nil {
		return nil, cableHTTPError(err)
	}
	if status != 200 {
		code := micHTTP
		if status == 407 {
			code = micProxy
		}
		return nil, componentFailure(code, fmt.Errorf("download VB-CABLE: HTTP %d", status))
	}
	total, _ := query(5) // Content-Length is optional
	if total > vbCablePackageLimit {
		return nil, componentFailure(micPackage, errors.New("VB-CABLE package too large"))
	}
	buf := make([]byte, 16<<10)
	var body bytes.Buffer
	var last time.Time
	for {
		if err := ctx.Err(); err != nil {
			return nil, cableHTTPError(err)
		}
		var n uint32
		if ok, _, err := httpRead.Call(req, uintptr(unsafe.Pointer(&buf[0])), uintptr(len(buf)), uintptr(unsafe.Pointer(&n))); ok == 0 {
			return nil, cableHTTPError(fmt.Errorf("%d/%d bytes: %w", body.Len(), total, err))
		}
		if ctx.Err() != nil {
			return nil, cableHTTPError(ctx.Err())
		}
		if n == 0 {
			break
		}
		if body.Len()+int(n) > vbCablePackageLimit {
			return nil, componentFailure(micPackage, errors.New("VB-CABLE package too large"))
		}
		body.Write(buf[:n])
		if time.Since(last) >= 200*time.Millisecond || body.Len() == int(total) {
			fmt.Printf("download %d %d\n", body.Len(), total)
			last = time.Now()
		}
	}
	if total != 0 && body.Len() != int(total) {
		return nil, cableHTTPError(errors.New("incomplete VB-CABLE download"))
	}
	return verifiedCable(&body)
}
