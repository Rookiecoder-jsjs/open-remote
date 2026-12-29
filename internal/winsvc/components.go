// SPDX-License-Identifier: GPL-3.0-only
// OpenRemote original portions only. Copyright (c) 2026 pepedd864.
// See LICENSE and NOTICE (GPLv3 section 7(b) attribution). No warranty.
// Third-party materials retain their own licenses. See THIRD_PARTY.md.

package winsvc

import (
	"crypto/sha256"
	"errors"
	"fmt"
	"io"
	"os"
	"path/filepath"
	"strings"
)

// Stable command exit codes, also consumed by the Windows desktop. Do not
// forward arbitrary paths, installer output or system messages to a peer.
const (
	componentRestart = 14
	componentArch    = 15
	componentCorrupt = 16
	vddRepair        = 17
	vddMissing       = 18
	vddCheckFailed   = 19
	vddConfigFailed  = 20
	vddDriverFailed  = 21
	vddDisableFailed = 22
	vddBusy          = 23
	micTimeout       = 30
	micNetwork       = 31
	micTLS           = 32
	micHTTP          = 33
	micPackage       = 34
	micUnpack        = 35
	micSetup         = 36
	micLocal         = 37
	micProxy         = 38
)

type componentError struct {
	code int
	err  error
}

func (e *componentError) Error() string { return e.err.Error() }
func (e *componentError) Unwrap() error { return e.err }
func componentFailure(code int, err error) error {
	return &componentError{code, err}
}
func componentCode(err error) int {
	var e *componentError
	if errors.As(err, &e) {
		return e.code
	}
	return 1
}

const vbCableURL = "https://download.vb-audio.com/Download_CABLE/VBCABLE_Driver_Pack46.zip"
const vbCableSHA256 = "bc44e8974191a5a2427d6c979e2dab08dbb09925f3f435dfa2f0ba3e45b6eb90"
const vbCablePackageLimit = 2 << 20

func verifiedCable(r io.Reader) ([]byte, error) {
	data, err := io.ReadAll(io.LimitReader(r, vbCablePackageLimit+1))
	if err != nil {
		return nil, err
	}
	if len(data) > vbCablePackageLimit || fmt.Sprintf("%x", sha256.Sum256(data)) != vbCableSHA256 {
		return nil, componentFailure(micPackage, errors.New("VB-CABLE package size or SHA-256 mismatch"))
	}
	return data, nil
}

var vddPackage = map[string]string{
	"MttVDD.inf": "550d211fe481e74dfe3f9d724ed78be48b3a9113405965d683d9373e8d672f5d",
	"MttVDD.dll": "c9ca837f57a98fbd43bc416a7f535a95843626e7759eaf85cf0cd7ce334dbb05",
	"mttvdd.cat": "08a0093fc9b2e32b287a6f8a77ca4de0a31830d29fc33d2b13a918dc859468f6",
}

func verifyDisplayFiles(dir string) error {
	for name, want := range vddPackage {
		path := filepath.Join(dir, name)
		info, err := os.Lstat(path)
		if err != nil {
			return err
		}
		if !info.Mode().IsRegular() || info.Size() > 2<<20 {
			return componentFailure(componentCorrupt, fmt.Errorf("invalid display package file: %s", name))
		}
		data, err := os.ReadFile(path)
		if err != nil {
			return err
		}
		if fmt.Sprintf("%x", sha256.Sum256(data)) != want {
			return componentFailure(componentCorrupt, fmt.Errorf("unexpected display package hash: %s", name))
		}
	}
	return nil
}

func isVDDHardware(ids []string) bool {
	for _, id := range ids {
		if strings.EqualFold(id, `Root\MttVDD`) || strings.EqualFold(id, "MttVDD") {
			return true
		}
	}
	return false
}

// A disabled device is the normal idle state. Other problem codes are
// actionable even if a previous installation left a matching registry key.
func displayHealth(recorded, present, bound, started bool, problem uint32, reboot bool) int {
	switch {
	case reboot || problem == 14:
		return componentRestart
	case !recorded && !present:
		return vddMissing
	case !recorded || !present || !bound:
		return vddRepair
	case problem == 22 || (problem == 0 && started):
		return 0
	default:
		return vddRepair
	}
}
