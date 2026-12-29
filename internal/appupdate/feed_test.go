// SPDX-License-Identifier: GPL-3.0-only
// OpenRemote original portions only. Copyright (c) 2026 pepedd864.
// See LICENSE and NOTICE (GPLv3 section 7(b) attribution). No warranty.
// Third-party materials retain their own licenses. See THIRD_PARTY.md.

package appupdate

import (
	"context"
	"crypto/ed25519"
	"encoding/base64"
	"encoding/json"
	"net/http"
	"net/http/httptest"
	"strings"
	"testing"
	"time"
)

func TestSignedChecksum(t *testing.T) {
	public, private, err := ed25519.GenerateKey(nil)
	if err != nil {
		t.Fatal(err)
	}
	key, digest := base64.StdEncoding.EncodeToString(public), strings.Repeat("ab", 32)
	payload := `{"serial":1,"releases":[{"tag_name":"v0.4.0","assets":[{"name":"open-remote-windows-x64.zip","sha256":"` + digest + `"},{"name":"open-remote-android.apk","sha256":"` + strings.Repeat("cd", 32) + `"}]},{"tag_name":"v0.3.9","yanked":true,"assets":[{"name":"open-remote-windows-x64.zip","sha256":"` + digest + `"}]}]}`
	signed, err := json.Marshal(map[string]any{"payload": payload, "signature": ed25519.Sign(private, []byte(payload))})
	if err != nil {
		t.Fatal(err)
	}
	server := httptest.NewServer(http.HandlerFunc(func(w http.ResponseWriter, r *http.Request) {
		switch r.URL.Path {
		case "/good":
			w.Write(signed)
		case "/changed":
			w.Write([]byte(strings.Replace(string(signed), "v0.4.0", "v0.5.0", 1)))
		default:
			http.NotFound(w, r)
		}
	}))
	defer server.Close()
	for _, test := range []struct {
		name, path, version, digest string
		ok                          bool
	}{
		{"listed", "/good", "0.4.0", digest, true},
		{"other version", "/good", "0.4.1", digest, false},
		{"other package", "/good", "0.4.0", strings.Repeat("cd", 32), false},
		{"withdrawn", "/good", "0.3.9", digest, false},
		{"changed", "/changed", "0.5.0", digest, false},
	} {
		urls := []string{server.URL + "/missing", server.URL + test.path}
		err := signedChecksum(context.Background(), server.Client(), urls, key, test.version, test.digest)
		if (err == nil) != test.ok {
			t.Errorf("%s: %v", test.name, err)
		}
	}
	if feedLists(signed, feedKey, "0.4.0", digest) {
		t.Error("accepted a feed signed with another key")
	}
}

func TestFetchSignedFeedSelectsHighestValidSerial(t *testing.T) {
	public, private, err := ed25519.GenerateKey(nil)
	if err != nil {
		t.Fatal(err)
	}
	_, otherPrivate, err := ed25519.GenerateKey(nil)
	if err != nil {
		t.Fatal(err)
	}
	key := base64.StdEncoding.EncodeToString(public)
	sign := func(payload string, signer ed25519.PrivateKey) []byte {
		data, err := json.Marshal(map[string]any{
			"payload":   payload,
			"signature": ed25519.Sign(signer, []byte(payload)),
		})
		if err != nil {
			t.Fatal(err)
		}
		return data
	}

	older := sign(`{"serial":4,"pages":["http://plain.example/{tag}","https://cnb.example/releases/tag/{tag}"],"releases":[{"tag_name":"v0.4.0"}]}`, private)
	newer := sign(`{"serial":7,"pages":["https://cnb.example/releases/tag/{tag}"],"releases":[{"tag_name":"v0.4.1","body":"notes"}]}`, private)
	forged := sign(`{"serial":99,"pages":["https://evil.example/{tag}"],"releases":[{"tag_name":"v9.9.9"}]}`, otherPrivate)

	server := httptest.NewServer(http.HandlerFunc(func(w http.ResponseWriter, r *http.Request) {
		switch r.URL.Path {
		case "/older":
			w.Write(older)
		case "/newer":
			w.Write(newer)
		case "/forged":
			w.Write(forged)
		default:
			http.NotFound(w, r)
		}
	}))
	defer server.Close()

	feed, err := FetchSignedFeed(
		context.Background(),
		server.Client(),
		[]string{server.URL + "/missing", server.URL + "/older", server.URL + "/forged", server.URL + "/newer"},
		key,
		150*time.Millisecond,
	)
	if err != nil {
		t.Fatal(err)
	}
	if feed.Serial != 7 || len(feed.Releases) != 1 || feed.Releases[0].TagName != "v0.4.1" {
		t.Fatalf("unexpected feed: %+v", feed)
	}
	if len(feed.Pages) != 1 || feed.Pages[0] != "https://cnb.example/releases/tag/{tag}" {
		t.Fatalf("unexpected pages: %+v", feed.Pages)
	}
	parsedOlder, err := ParseSignedFeed(older, key)
	if err != nil {
		t.Fatal(err)
	}
	if len(parsedOlder.Pages) != 1 || parsedOlder.Pages[0] != "https://cnb.example/releases/tag/{tag}" {
		t.Fatalf("expected non-https page filtered out, got %+v", parsedOlder.Pages)
	}
}
