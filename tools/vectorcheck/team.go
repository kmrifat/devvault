// The team vault half of vectorcheck: SPEC §11, against team.json.
package main

import (
	"bytes"
	"crypto/ed25519"
	"crypto/sha256"
	"encoding/base64"
	"encoding/json"
	"errors"
	"io"
	"os"
	"path/filepath"
	"strings"
	"unicode/utf8"

	"golang.org/x/crypto/curve25519"
	"golang.org/x/crypto/hkdf"
	"golang.org/x/crypto/nacl/box"
)

const teamLabel = "devvault/team/v1"

func unb64(s string) []byte { return must(base64.StdEncoding.DecodeString(s)) }

type identity struct {
	sign      ed25519.PrivateKey
	boxSecret []byte
	boxPublic []byte
}

func (id identity) signPublic() []byte { return id.sign.Public().(ed25519.PublicKey) }

// SPEC §11.3
func deriveIdentity(seed []byte) identity {
	expand := func(info string) []byte {
		out := make([]byte, 32)
		must(io.ReadFull(hkdf.New(sha256.New, seed, []byte(teamLabel+"/identity"), []byte(teamLabel+info)), out))
		return out
	}
	box := expand("/identity-box")
	return identity{
		sign:      ed25519.NewKeyFromSeed(expand("/identity-sign")),
		boxSecret: box,
		boxPublic: must(curve25519.X25519(box, curve25519.Basepoint)),
	}
}

// SPEC §11.4: the first 100 bits, as 20 Crockford base32 characters.
func fingerprint(kind string, data []byte) string {
	sum := sha256.Sum256(append([]byte(teamLabel+"/fingerprint|"+kind+"\n"), data...))
	var sb strings.Builder
	for i := 0; i < 20; i++ {
		v := 0
		for bit := i * 5; bit < i*5+5; bit++ {
			v = v<<1 | int(sum[bit/8]>>(7-bit%8))&1
		}
		if i > 0 && i%4 == 0 {
			sb.WriteByte('-')
		}
		sb.WriteByte(crockford[v])
	}
	return sb.String()
}

// SPEC §11.6
func validName(name string) bool {
	if n := utf8.RuneCountInString(name); n < 1 || n > 100 || strings.TrimSpace(name) != name {
		return false
	}
	for _, c := range name {
		if c <= 0x1F || c >= 0x7F && c <= 0x9F || c >= 0x2028 && c <= 0x202E ||
			c >= 0x2066 && c <= 0x2069 || c == 0xFEFF {
			return false
		}
	}
	return true
}

type publicKeys struct {
	SignPublic []byte `json:"sign_public"`
	BoxPublic  []byte `json:"box_public"`
}

type joinRequest struct {
	Name string `json:"name"`
	publicKeys
}

// SPEC §11.5
func parseJoinRequest(text string) (joinRequest, error) {
	var r joinRequest
	body, found := strings.CutPrefix(strings.TrimSpace(text), "devvault-join:1:")
	raw, err := base64.RawURLEncoding.DecodeString(body)
	if !found || err != nil || len(raw) <= 64 {
		return r, errors.New("not a join request")
	}
	if err := json.Unmarshal(raw[64:], &r); err != nil {
		return r, err
	}
	if len(r.SignPublic) != 32 || len(r.BoxPublic) != 32 || !validName(r.Name) {
		return r, errors.New("bad payload")
	}
	message := append([]byte(teamLabel+"/join-request\n"), raw[64:]...)
	if !ed25519.Verify(r.SignPublic, message, raw[:64]) {
		return r, errors.New("bad signature")
	}
	return r, nil
}

// SPEC §11.7
func openWrap(id identity, vaultID, memberID, wantVkID string, wrapped []byte) ([]byte, error) {
	plaintext, opened := box.OpenAnonymous(nil, wrapped, (*[32]byte)(id.boxPublic), (*[32]byte)(id.boxSecret))
	context := []byte(teamLabel + "/vk-wrap|" + vaultID + "|" + memberID + "|")
	if !opened || len(plaintext) != len(context)+32 || !bytes.HasPrefix(plaintext, context) {
		return nil, errors.New("wrap does not open")
	}
	vk := plaintext[len(context):]
	if vkID(vk) != wantVkID {
		return nil, errors.New("not the key vk_id names")
	}
	return vk, nil
}

type teamVectors struct {
	Identities []struct {
		Name        string `json:"name"`
		Seed        []byte `json:"seed"`
		Printed     string `json:"printed"`
		Fingerprint string `json:"fingerprint"`
		JoinRequest string `json:"join_request"`
		publicKeys
	} `json:"identities"`
	MemberWraps []struct {
		About    string `json:"about"`
		Identity int    `json:"identity"`
		VaultID  string `json:"vault_id"`
		MemberID string `json:"member_id"`
		VkID     string `json:"vk_id"`
		Wrapped  []byte `json:"wrapped"`
		Vk       []byte `json:"vk"`
	} `json:"member_wraps"`
}

func checkTeam(dir string) {
	var v teamVectors
	must(0, json.Unmarshal(must(os.ReadFile(filepath.Join(dir, "team.json"))), &v))
	if len(v.Identities) < 2 {
		fail("team identities is empty")
	}
	checkIdentities(v)
	checkMemberWraps(v)
}

func checkIdentities(v teamVectors) {
	for _, want := range v.Identities {
		id := deriveIdentity(want.Seed)
		if !bytes.Equal(id.signPublic(), want.SignPublic) || !bytes.Equal(id.boxPublic, want.BoxPublic) {
			fail("identity %s: derived keys", want.Name)
		}
		if encodeRecoveryKey(want.Seed) != want.Printed {
			fail("identity %s: printed form", want.Name)
		}
		keys := append(append([]byte{}, want.SignPublic...), want.BoxPublic...)
		if fingerprint("identity", keys) != want.Fingerprint {
			fail("identity %s: fingerprint", want.Name)
		}
		r := must(parseJoinRequest(want.JoinRequest))
		if r.Name != want.Name || !bytes.Equal(r.SignPublic, want.SignPublic) || !bytes.Equal(r.BoxPublic, want.BoxPublic) {
			fail("join request of %s", want.Name)
		}
		// Ed25519 is deterministic: signing the payload again gives the
		// same bytes.
		raw := must(base64.RawURLEncoding.DecodeString(strings.TrimPrefix(want.JoinRequest, "devvault-join:1:")))
		if !bytes.Equal(ed25519.Sign(id.sign, append([]byte(teamLabel+"/join-request\n"), raw[64:]...)), raw[:64]) {
			fail("join request of %s: signature", want.Name)
		}
		raw[0] ^= 1
		if _, err := parseJoinRequest("devvault-join:1:" + base64.RawURLEncoding.EncodeToString(raw)); err == nil {
			fail("a changed join request was accepted")
		}
	}
	ok("team identities, fingerprints, join requests (%d)", len(v.Identities))
}

func checkMemberWraps(v teamVectors) {
	opened := 0
	for _, w := range v.MemberWraps {
		vk, err := openWrap(deriveIdentity(v.Identities[w.Identity].Seed), w.VaultID, w.MemberID, w.VkID, w.Wrapped)
		if (err == nil) != (w.Vk != nil) || !bytes.Equal(vk, w.Vk) {
			fail("member wrap %q: %v", w.About, err)
		}
		if err == nil {
			opened++
		}
	}
	if opened == 0 || opened == len(v.MemberWraps) {
		fail("member_wraps needs wraps that open and wraps that don't")
	}
	ok("member wraps (%d, %d refused)", len(v.MemberWraps), len(v.MemberWraps)-opened)
}
