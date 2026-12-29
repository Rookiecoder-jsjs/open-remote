// SPDX-License-Identifier: GPL-3.0-only
// OpenRemote original portions only. Copyright (c) 2026 pepedd864.
// See LICENSE and NOTICE (GPLv3 section 7(b) attribution). No warranty.
// Third-party materials retain their own licenses. See THIRD_PARTY.md.

//go:build darwin && !ios && cgo

// The system launch daemon has no network listener and no key export API.
package main

/*
#cgo CFLAGS: -fblocks
#cgo LDFLAGS: -framework Foundation -framework Security
int ORRun(void);
*/
import "C"

import (
	"bytes"
	"crypto/ed25519"
	"crypto/rand"
	"crypto/x509"
	"crypto/x509/pkix"
	"encoding/hex"
	"encoding/json"
	"errors"
	"io"
	"math/big"
	"os"
	"path/filepath"
	"regexp"
	"runtime"
	"strconv"
	"strings"
	"sync"
	"syscall"
	"time"
	"unsafe"
)

func main() {
	runtime.LockOSThread()
	if os.Geteuid() != 0 {
		os.Exit(1)
	}
	os.Exit(int(C.ORRun()))
}

// Both namespace and UID come from the authenticated connection, never the request.
type store struct {
	dir, label string
	owner      uint32
}
type request struct {
	Action string `json:"action"`
	Slot   string `json:"slot"`
	Pin    string `json:"pin"`
	Data   []byte `json:"data"`
}

var slotPattern = regexp.MustCompile("^[a-f0-9]{8}-[a-f0-9]{4}-[a-f0-9]{4}-[a-f0-9]{4}-[a-f0-9]{12}$")

func (s store) read(path string) ([]byte, error) {
	f, err := os.OpenFile(path, os.O_RDONLY|syscall.O_NOFOLLOW|syscall.O_NONBLOCK, 0)
	if err != nil {
		return nil, err
	}
	defer f.Close()
	stat, err := f.Stat()
	if err != nil || !stat.Mode().IsRegular() || stat.Mode().Perm() != 0600 || stat.Size() != ed25519.SeedSize || stat.Sys().(*syscall.Stat_t).Uid != s.owner || stat.Sys().(*syscall.Stat_t).Nlink != 1 {
		return nil, os.ErrPermission
	}
	seed := make([]byte, ed25519.SeedSize)
	_, err = io.ReadFull(f, seed)
	return seed, err
}

// Never truncate or replace an identity, even if two instances enroll at once.
func (s store) add(path string, seed []byte) error {
	f, err := os.CreateTemp(s.dir, "."+s.label+".")
	if err != nil {
		return err
	}
	defer os.Remove(f.Name())
	if _, err = f.Write(seed); err == nil {
		err = f.Sync()
	}
	closeErr := f.Close()
	if err != nil {
		return err
	}
	if closeErr != nil {
		return closeErr
	}
	return os.Link(f.Name(), path)
}

// Only TLS 1.3 CertificateVerify, for SHA256 or SHA384 transcript hashes.
// Cert issuance is internal. Never provide a generic message signing oracle.
func handshake(data []byte) bool {
	for _, role := range []string{"server", "client"} {
		prefix := strings.Repeat(" ", 64) + "TLS 1.3, " + role + " CertificateVerify\x00"
		if (len(data) == len(prefix)+32 || len(data) == len(prefix)+48) && bytes.HasPrefix(data, []byte(prefix)) {
			return true
		}
	}
	return false
}

func (s store) handle(uid uint32, body []byte) []byte {
	var r request
	if uid == 0 || len(body) > 1024 || json.Unmarshal(body, &r) != nil || !slotPattern.MatchString(r.Slot) || len(r.Pin) != 64 {
		return nil
	}
	pin, err := hex.DecodeString(r.Pin)
	if err != nil {
		return nil
	}
	path := filepath.Join(s.dir, s.label+"."+strconv.FormatUint(uint64(uid), 10)+"."+r.Slot)
	if r.Action == "adopt" {
		defer clear(r.Data)
		if len(r.Data) != ed25519.SeedSize {
			return nil
		}
		key := ed25519.NewKeyFromSeed(r.Data)
		defer clear(key)
		if !bytes.Equal(pin, key.Public().(ed25519.PublicKey)) {
			return nil
		}
		if _, err = os.Lstat(path); errors.Is(err, os.ErrNotExist) {
			if err = s.add(path, r.Data); err != nil && !errors.Is(err, os.ErrExist) {
				return nil
			}
		} else if err != nil {
			return nil
		}
	}
	seed, err := s.read(path)
	if err != nil {
		return nil
	}
	defer clear(seed)
	key := ed25519.NewKeyFromSeed(seed)
	defer clear(key)
	if !bytes.Equal(pin, key.Public().(ed25519.PublicKey)) {
		return nil
	}
	switch r.Action {
	case "adopt":
		return pin
	case "certificate":
		now := time.Now()
		cert := &x509.Certificate{SerialNumber: big.NewInt(1), Subject: pkix.Name{CommonName: "OpenRemote"}, NotBefore: now.Add(-24 * time.Hour), NotAfter: now.AddDate(10, 0, 0), KeyUsage: x509.KeyUsageDigitalSignature}
		der, err := x509.CreateCertificate(rand.Reader, cert, cert, key.Public(), key)
		if err == nil {
			return der
		}
	case "sign":
		if handshake(r.Data) {
			return ed25519.Sign(key, r.Data)
		}
	}
	return nil
}

var transaction sync.Mutex

//export ORPairingReply
func ORPairingReply(user C.uint, input unsafe.Pointer, length C.int, output unsafe.Pointer) C.int {
	if length < 1 || length > 1024 {
		return 0
	}
	const label = "org.openremote.app.pairing"
	transaction.Lock()
	defer transaction.Unlock()
	store := store{"/private/var/db", label, 0}
	result := store.handle(uint32(user), unsafe.Slice((*byte)(input), int(length)))
	if len(result) > 1024 {
		return 0
	}
	return C.int(copy(unsafe.Slice((*byte)(output), 1024), result))
}
