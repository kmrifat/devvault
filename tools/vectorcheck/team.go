// The team vault half of vectorcheck: SPEC §11, against team.json.
package main

import (
	"bytes"
	"crypto/ed25519"
	"crypto/sha256"
	"encoding/base64"
	"encoding/hex"
	"encoding/json"
	"errors"
	"fmt"
	"io"
	"os"
	"path/filepath"
	"reflect"
	"regexp"
	"slices"
	"strconv"
	"strings"
	"time"
	"unicode/utf8"

	"golang.org/x/crypto/blake2b"
	"golang.org/x/crypto/chacha20poly1305"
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

type signedList struct {
	List      []byte `json:"list"`
	Signature []byte `json:"signature"`
}

type member struct {
	ID      string `json:"id"`
	Role    string `json:"role"`
	AddedAt string `json:"added_at"`
	publicKeys
}

type memberList struct {
	Schema   int      `json:"schema"`
	VaultID  string   `json:"vault_id"`
	Version  int      `json:"version"`
	VkID     string   `json:"vk_id"`
	SignedBy string   `json:"signed_by"`
	SignedAt string   `json:"signed_at"`
	Members  []member `json:"members"`
	Names    []byte   `json:"names"`
	Previous *string  `json:"previous"`
}

type pin struct {
	Version  int      `json:"version"`
	ListHash string   `json:"list_hash"`
	Owners   [][]byte `json:"owners"`
}

func (l memberList) owners() [][]byte {
	var keys [][]byte
	for _, m := range l.Members {
		if m.Role == "owner" {
			keys = append(keys, m.SignPublic)
		}
	}
	return keys
}

func (l memberList) signKeyOf(id string) []byte {
	for _, m := range l.Members {
		if m.ID == id {
			return m.SignPublic
		}
	}
	return nil
}

var (
	errMalformed  = errors.New("malformed")
	errUntrusted  = errors.New("untrusted")
	errRolledBack = errors.New("rolledBack")
	errForked     = errors.New("forked")
)

var (
	uuidForm  = regexp.MustCompile(`^[0-9a-f]{8}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{12}$`)
	hex32Form = regexp.MustCompile(`^[0-9a-f]{64}$`)
)

func isTime(s string) bool {
	_, err := time.Parse(time.RFC3339, s)
	return err == nil && strings.HasSuffix(s, "Z")
}

// SPEC §11.6
func parseList(data []byte, vaultID string) (memberList, error) {
	var l memberList
	if json.Unmarshal(data, &l) != nil || l.Schema != 1 || l.VaultID != vaultID || l.Version < 1 || l.Version >= 1<<53 ||
		(l.Previous == nil) != (l.Version == 1) || l.Previous != nil && !hex32Form.MatchString(*l.Previous) ||
		!hex32Form.MatchString(l.VkID) || !uuidForm.MatchString(l.SignedBy) || !isTime(l.SignedAt) || len(l.Members) < 1 || len(l.Members) > 256 || len(l.owners()) == 0 {
		return l, errMalformed
	}
	seen := map[string]bool{}
	for _, m := range l.Members {
		if len(m.SignPublic) != 32 || len(m.BoxPublic) != 32 || !uuidForm.MatchString(m.ID) || !isTime(m.AddedAt) ||
			seen["id"+m.ID] || seen["sign"+string(m.SignPublic)] || seen["box"+string(m.BoxPublic)] {
			return l, errMalformed
		}
		seen["id"+m.ID], seen["sign"+string(m.SignPublic)], seen["box"+string(m.BoxPublic)] = true, true, true
	}
	return l, nil
}

func listHash(list []byte) string { return hexSHA256(list) }

func listSignedBy(s signedList, key []byte) bool {
	return ed25519.Verify(key, append([]byte(teamLabel+"/member-list\n"), s.List...), s.Signature)
}

// SPEC §11.8: the walk from a pin to the current list, then the whole
// history.
func verifyLists(vaultID string, entries []signedList, p pin) (memberList, error) {
	var lists []memberList
	for i, s := range entries {
		l, err := parseList(s.List, vaultID)
		if err != nil || len(s.Signature) != 64 || i == 0 && l.Version != 1 || i > 0 && l.Version <= lists[i-1].Version {
			return l, errMalformed
		}
		lists = append(lists, l)
	}
	if len(lists) < 1 || len(lists) > 1024 {
		return memberList{}, errMalformed
	}
	current := lists[len(lists)-1]

	trusted := p.Owners
	for i, l := range lists {
		if l.Version < p.Version {
			continue
		}
		if l.Version == p.Version {
			if listHash(entries[i].List) != p.ListHash {
				return l, errForked
			}
		} else if !slices.ContainsFunc(trusted, func(key []byte) bool { return listSignedBy(entries[i], key) }) {
			return l, errUntrusted
		}
		trusted = l.owners()
	}
	if current.Version < p.Version {
		return current, errRolledBack
	}

	for i, l := range lists {
		before := l
		if i > 0 {
			before = lists[i-1]
			if *l.Previous != listHash(entries[i-1].List) {
				return l, errUntrusted
			}
		}
		key := before.signKeyOf(l.SignedBy)
		isOwner := slices.ContainsFunc(before.owners(), func(o []byte) bool { return bytes.Equal(o, key) })
		if !isOwner || !listSignedBy(entries[i], key) {
			return l, errUntrusted
		}
	}
	return current, nil
}

type teamHeader struct {
	Format        string            `json:"format"`
	FormatVersion int               `json:"format_version"`
	VaultType     string            `json:"vault_type"`
	VaultID       string            `json:"vault_id"`
	MemberLists   []signedList      `json:"member_lists"`
	WrappedVk     map[string][]byte `json:"wrapped_vk"`
}

// SPEC §11.6
func parseTeamHeader(data []byte) (teamHeader, error) {
	var h teamHeader
	if err := json.Unmarshal(data, &h); err != nil {
		return h, err
	}
	if h.Format != "devvault" || h.FormatVersion != 2 || h.VaultType != "team" {
		return h, errMalformed
	}
	return h, nil
}

// openTeamVault is what a member's device does with a vault.json (SPEC
// §11.8, §11.7): check the lists against its pin, then open its own wrap.
func openTeamVault(h teamHeader, vaultID string, p pin, id identity) (memberList, []byte, error) {
	if h.VaultID != vaultID {
		return memberList{}, nil, errMalformed
	}
	l, err := verifyLists(vaultID, h.MemberLists, p)
	if err != nil {
		return l, nil, err
	}
	for _, m := range l.Members {
		if bytes.Equal(m.SignPublic, id.signPublic()) && bytes.Equal(m.BoxPublic, id.boxPublic) {
			vk, err := openWrap(id, vaultID, m.ID, l.VkID, h.WrappedVk[m.ID])
			return l, vk, err
		}
	}
	return l, nil, errors.New("not a member")
}

type invitation struct {
	VaultID string `json:"vault_id"`
	pin
}

func parseInvitation(text string) (invitation, []byte) {
	payload := must(base64.RawURLEncoding.DecodeString(strings.TrimPrefix(text, "devvault-team:1:")))
	var i invitation
	must(0, json.Unmarshal(payload, &i))
	return i, payload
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
	MemberList struct {
		VaultID string `json:"vault_id"`
		Vk      []byte `json:"vk"`
		signedList
		ListHash              string            `json:"list_hash"`
		SignedByIdentity      int               `json:"signed_by_identity"`
		VaultName             string            `json:"vault_name"`
		Names                 map[string]string `json:"names"`
		Invitation            string            `json:"invitation"`
		InvitationFingerprint string            `json:"invitation_fingerprint"`
	} `json:"member_list"`
	MemberListChains []struct {
		About       string       `json:"about"`
		VaultID     string       `json:"vault_id"`
		Pin         pin          `json:"pin"`
		MemberLists []signedList `json:"member_lists"`
		Result      string       `json:"result"`
	} `json:"member_list_chains"`
	VaultJSON struct {
		Vk         []byte `json:"vk"`
		Created    string `json:"created"`
		WithBen    string `json:"with_ben"`
		Invitation string `json:"invitation"`
	} `json:"vault_json"`
}

func checkTeam(dir string) {
	var v teamVectors
	must(0, json.Unmarshal(must(os.ReadFile(filepath.Join(dir, "team.json"))), &v))
	if len(v.Identities) < 2 {
		fail("team identities is empty")
	}
	checkIdentities(v)
	checkMemberWraps(v)
	checkMemberLists(v)
	checkTeamHeader(v)
	checkMiniTeamVault(dir)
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

func hexSHA256(data []byte) string {
	sum := sha256.Sum256(data)
	return hex.EncodeToString(sum[:])
}

// SPEC §11.6: the names sealed in a list.
func openNames(l memberList, vk []byte) (string, map[string]string) {
	var names struct {
		Vault   string            `json:"vault"`
		Members map[string]string `json:"members"`
	}
	must(0, json.Unmarshal(must(openEnvelope(vk, l.VaultID, l.VaultID, "member_names", l.Names)), &names))
	return names.Vault, names.Members
}

func checkMemberLists(v teamVectors) {
	one := v.MemberList
	signer := deriveIdentity(v.Identities[one.SignedByIdentity].Seed)
	if !listSignedBy(one.signedList, signer.signPublic()) || listHash(one.List) != one.ListHash {
		fail("member list signature or hash")
	}
	if !bytes.Equal(ed25519.Sign(signer.sign, append([]byte(teamLabel+"/member-list\n"), one.List...)), one.Signature) {
		fail("member list: signing it again")
	}
	l := must(parseList(one.List, one.VaultID))
	if vkID(one.Vk) != l.VkID || !bytes.Equal(l.signKeyOf(l.SignedBy), signer.signPublic()) {
		fail("member list vk_id or signed_by")
	}
	if vault, names := openNames(l, one.Vk); vault != one.VaultName || !reflect.DeepEqual(names, one.Names) {
		fail("member names")
	}

	invited, payload := parseInvitation(one.Invitation)
	if invited.VaultID != one.VaultID || invited.Version != l.Version || invited.ListHash != one.ListHash ||
		!reflect.DeepEqual(invited.Owners, l.owners()) ||
		fingerprint("invitation", payload) != one.InvitationFingerprint {
		fail("invitation")
	}
	ok("member list: signature, names, invitation")

	results := map[string]bool{}
	for _, c := range v.MemberListChains {
		current, err := verifyLists(c.VaultID, c.MemberLists, c.Pin)
		got := strconv.Itoa(current.Version)
		if err != nil {
			got = err.Error()
		}
		if got != c.Result {
			fail("member lists %q: %s, want %s", c.About, got, c.Result)
		}
		results[got] = true
	}
	for _, want := range []string{"1", "3", "untrusted", "rolledBack", "forked", "malformed"} {
		if !results[want] {
			fail("member_list_chains has no case that gives %s", want)
		}
	}
	ok("member list chains (%d)", len(v.MemberListChains))
}

func checkTeamHeader(v teamVectors) {
	ana, ben := deriveIdentity(v.Identities[0].Seed), deriveIdentity(v.Identities[1].Seed)
	created := must(parseTeamHeader([]byte(v.VaultJSON.Created)))
	withBen := must(parseTeamHeader([]byte(v.VaultJSON.WithBen)))
	invited, _ := parseInvitation(v.VaultJSON.Invitation)

	// Ana's device pinned the list it made.
	first := must(parseList(created.MemberLists[0].List, created.VaultID))
	own := pin{Version: 1, ListHash: listHash(created.MemberLists[0].List), Owners: first.owners()}
	for _, c := range []struct {
		about  string
		header teamHeader
		pin    pin
		id     identity
		opens  bool
	}{
		{"Ana opens the new vault", created, own, ana, true},
		{"Ben is not in it yet", created, own, ben, false},
		{"Ana opens it with Ben added", withBen, own, ana, true},
		{"Ben opens it from his invitation", withBen, invited.pin, ben, true},
		{"rolled back for Ben", created, invited.pin, ben, false},
	} {
		_, vk, err := openTeamVault(c.header, invited.VaultID, c.pin, c.id)
		if (err == nil) != c.opens || c.opens && !bytes.Equal(vk, v.VaultJSON.Vk) {
			fail("team vault.json: %s: %v", c.about, err)
		}
	}
	ok("team vault.json: created, member added, opened by each")
}

// SPEC §9: the id a blob gets under a new key.
func rotatedBlobID(newVk []byte, oldID string) string {
	h := must(blake2b.New256(newVk))
	h.Write([]byte("devvault/v1/rotated-blob|" + oldID))
	b := h.Sum(nil)[:16]
	b[6], b[8] = b[6]&0x0F|0x40, b[8]&0x3F|0x80
	return fmt.Sprintf("%x-%x-%x-%x-%x", b[:4], b[4:6], b[6:8], b[8:10], b[10:])
}

func checkMiniTeamVault(dir string) {
	var want struct {
		VaultID    string            `json:"vault_id"`
		VaultName  string            `json:"vault_name"`
		Identities map[string][]byte `json:"identities"`
		Invitation string            `json:"invitation"`
		Version    int               `json:"version"`
		VkID       string            `json:"vk_id"`
		Names      map[string]string `json:"names"`
		Items      map[string]struct {
			Title         string `json:"title"`
			StorePassword string `json:"store_password"`
			BlobID        string `json:"blob_id"`
			Sha256        string `json:"sha256"`
		} `json:"items"`
		Apps     map[string]string `json:"apps"`
		Rotation struct {
			OldVk     []byte `json:"old_vk"`
			OldBlobID string `json:"old_blob_id"`
			Journal   []byte `json:"journal"`
		} `json:"rotation"`
	}
	must(0, json.Unmarshal(must(os.ReadFile(filepath.Join(dir, "mini-team-vault.json"))), &want))
	root := filepath.Join(dir, "mini-team-vault", want.VaultID)
	file := must(os.ReadFile(filepath.Join(root, "vault.json")))
	header := must(parseTeamHeader(file))
	invited, _ := parseInvitation(want.Invitation)

	// Both who stayed open it, from a pin older than the rotation.
	var vk []byte
	for _, name := range []string{"ana", "ben"} {
		l, key, err := openTeamVault(header, want.VaultID, invited.pin, deriveIdentity(want.Identities[name]))
		if err != nil || l.Version != want.Version || l.VkID != want.VkID {
			fail("mini-team-vault for %s: %v", name, err)
		}
		vault, names := openNames(l, key)
		if vault != want.VaultName || !reflect.DeepEqual(names, want.Names) {
			fail("mini-team-vault names")
		}
		vk = key
	}
	if _, _, err := openTeamVault(header, want.VaultID, invited.pin, deriveIdentity(want.Identities["cem"])); err == nil {
		fail("mini-team-vault opens for the removed member")
	}

	read := func(folder, id string) []byte {
		env := must(os.ReadFile(filepath.Join(root, folder, id+".enc")))
		if _, err := openEnvelope(want.Rotation.OldVk, want.VaultID, id, folders[folder], env); err == nil {
			fail("%s/%s still opens with the old key", folder, id)
		}
		return must(openEnvelope(vk, want.VaultID, id, folders[folder], env))
	}
	for id, item := range want.Items {
		var rec struct {
			ID     string `json:"id"`
			Title  string `json:"title"`
			Fields map[string]struct {
				Value string `json:"value"`
			} `json:"fields"`
			Attachments []struct {
				BlobID string `json:"blob_id"`
			} `json:"attachments"`
		}
		must(0, json.Unmarshal(read("items", id), &rec))
		if rec.ID != id || rec.Title != item.Title || rec.Fields["store_password"].Value != item.StorePassword ||
			len(rec.Attachments) != 1 || rec.Attachments[0].BlobID != item.BlobID {
			fail("mini-team-vault item %s", id)
		}
		if item.BlobID != rotatedBlobID(vk, want.Rotation.OldBlobID) {
			fail("mini-team-vault: derived blob id")
		}
		if hexSHA256(read("blobs", item.BlobID)) != item.Sha256 {
			fail("mini-team-vault: attachment of %s", id)
		}
	}
	for id, name := range want.Apps {
		var rec map[string]any
		must(0, json.Unmarshal(read("apps", id), &rec))
		if rec["name"] != name {
			fail("mini-team-vault app %s", id)
		}
	}
	if len(must(os.ReadDir(filepath.Join(root, "blobs")))) != 1 {
		fail("mini-team-vault: the old blob is still there")
	}

	// SPEC §11.10: the journal holds the new key and the whole vault.json.
	aad := []byte(teamLabel + "/rotation-journal|" + want.VaultID + "|" + vkID(want.Rotation.OldVk))
	journal := want.Rotation.Journal
	plain := must(must(chacha20poly1305.NewX(want.Rotation.OldVk)).Open(nil, journal[:24], journal[24:], aad))
	if plain[0] != 0 || !bytes.Equal(plain[1:33], vk) || !bytes.Equal(plain[33:], file) {
		fail("mini-team-vault: rotation journal")
	}
	ok("mini-team-vault: opened by both members, not by the removed one; %d item, %d app, journal",
		len(want.Items), len(want.Apps))
}
