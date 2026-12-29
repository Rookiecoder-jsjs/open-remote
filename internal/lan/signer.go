// SPDX-License-Identifier: GPL-3.0-only
// OpenRemote original portions only. Copyright (c) 2026 pepedd864.
// See LICENSE and NOTICE (GPLv3 section 7(b) attribution). No warranty.
// Third-party materials retain their own licenses. See THIRD_PARTY.md.

package lan

import (
	"crypto"
	"crypto/ed25519"
	"crypto/tls"
	"crypto/x509"
	"encoding/hex"
	"encoding/json"
	"io"
	"time"
)

// The app holds the authenticated XPC connection. Only a TLS handshake,
// never a video frame or a network command, can request a signature.
type serviceSigner struct {
	node *node
	pub  ed25519.PublicKey
}

func (n *node) useServiceCertificate(der []byte) error {
	if len(der) > 1024 {
		return errDenied
	}
	cert, err := x509.ParseCertificate(der)
	if err != nil {
		return errDenied
	}
	pub, ok := cert.PublicKey.(ed25519.PublicKey)
	if !ok || hex.EncodeToString(pub) != n.self.Pin || cert.CheckSignature(cert.SignatureAlgorithm, cert.RawTBSCertificate, cert.Signature) != nil {
		return errDenied
	}
	n.cert = tls.Certificate{Certificate: [][]byte{der}, PrivateKey: &serviceSigner{n, pub}, Leaf: cert}
	return nil
}

func (s *serviceSigner) Public() crypto.PublicKey { return s.pub }
func (s *serviceSigner) Sign(_ io.Reader, data []byte, opts crypto.SignerOpts) ([]byte, error) {
	if opts.HashFunc() != crypto.Hash(0) || len(data) > 160 {
		return nil, errDenied
	}
	n := s.node
	id := "sign-" + token()[4:36]
	done := make(chan json.RawMessage, 1)
	n.mu.Lock()
	n.replies[id] = done
	n.mu.Unlock()
	defer func() { n.mu.Lock(); delete(n.replies, id); n.mu.Unlock() }()
	n.emit(event{"kind": "pairing-sign", "ref": id, "data": data})
	select {
	case <-n.ctx.Done():
		return nil, n.ctx.Err()
	case <-time.After(3 * time.Second):
		return nil, errDenied
	case raw := <-done:
		var signature []byte
		if len(raw) > 128 || json.Unmarshal(raw, &signature) != nil || !ed25519.Verify(s.pub, data, signature) {
			return nil, errDenied
		}
		return signature, nil
	}
}
