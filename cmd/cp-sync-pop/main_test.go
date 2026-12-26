package main

import (
	"encoding/json"
	"fmt"
	"os"
	"path/filepath"
	"testing"
)

func TestRecordListEmptyObject(t *testing.T) {
	// Lua cjson encodes empty tables as {} unless array_mt is set.
	raw := `{"data":{"manifest":{"pop_id":"lon1"},"servers":[{"id":"host:x"}],"rules":[],"waf_policies":{},"waf_rules":{},"secrets":{}}}`
	var wrap exportResponse
	if err := json.Unmarshal([]byte(raw), &wrap); err != nil {
		t.Fatal(err)
	}
	if len(wrap.Data.Servers) != 1 {
		t.Fatalf("servers=%d", len(wrap.Data.Servers))
	}
	if len(wrap.Data.Secrets) != 0 {
		t.Fatalf("secrets=%v", wrap.Data.Secrets)
	}
	if len(wrap.Data.WafPolicies) != 0 {
		t.Fatalf("waf_policies=%v", wrap.Data.WafPolicies)
	}
}

func TestApplyBundleWritesCacheAndAccessProfiles(t *testing.T) {
	dir := t.TempDir()
	raw := `{"data":{"manifest":{"pop_id":"lon1"},
	  "servers":[{"id":"host:www.site.org","server_name":"www.site.org","pop_ids":["lon1"]}],
	  "rules":[],"waf_policies":[],"waf_rules":[],"secrets":[],
	  "access_profiles":[{"name":"vpn-only","allow_cidrs":["10.0.0.0/8"]}],
	  "cache":[{"server_name":"site.org","cache_enabled":true}]}}`
	var wrap exportResponse
	if err := json.Unmarshal([]byte(raw), &wrap); err != nil {
		t.Fatal(err)
	}
	sum, err := applyBundle(dir, "prod", "lon1", &wrap.Data, false, 10)
	if err != nil {
		t.Fatal(err)
	}
	if sum.Written["cache"] != 1 || sum.Written["access_profiles"] != 1 {
		t.Fatalf("written=%v", sum.Written)
	}
	for _, p := range []string{"cache/site.org.json", "access_profiles/prod/vpn-only.json"} {
		if _, err := os.Stat(filepath.Join(dir, p)); err != nil {
			t.Fatalf("missing %s: %v", p, err)
		}
	}
}

func TestOldExportWithoutNewKindsStillDecodes(t *testing.T) {
	raw := `{"data":{"manifest":{"pop_id":"lon1"},"servers":[],"rules":[],"waf_policies":[],"waf_rules":[],"secrets":[]}}`
	var wrap exportResponse
	if err := json.Unmarshal([]byte(raw), &wrap); err != nil {
		t.Fatal(err)
	}
	if len(wrap.Data.Cache) != 0 || len(wrap.Data.AccessProfiles) != 0 {
		t.Fatal("expected empty new kinds")
	}
}
func TestUntaggedServerIsOnEveryPOP(t *testing.T) {
	for _, v := range []any{nil, []any{}, map[string]any{}, []string{}} {
		if !popIDsContain(v, "pop0") {
			t.Errorf("popIDsContain(%#v, pop0) = false, want true (untagged = all POPs)", v)
		}
	}
	if popIDsContain([]any{"lon1"}, "pop0") {
		t.Error("explicit [lon1] must not match pop0")
	}
	if !popIDsContain(map[string]any{"pop0": true}, "pop0") {
		t.Error("legacy map form must still match")
	}
}

func TestUntaggedServerMissingFromExportIsPruned(t *testing.T) {
	dir := t.TempDir()
	p := filepath.Join(dir, "servers", "prod", "host:untagged.example.json")
	if err := os.MkdirAll(filepath.Dir(p), 0o755); err != nil {
		t.Fatal(err)
	}
	if err := os.WriteFile(p, []byte(`{"id":"host:untagged.example"}`), 0o644); err != nil {
		t.Fatal(err)
	}
	sum, err := applyBundle(dir, "prod", "pop0", &bundle{}, false, 10)
	if err != nil {
		t.Fatal(err)
	}
	if sum.Removed["servers"] != 1 || exists(p) {
		t.Fatalf("untagged server the CP no longer exports should be pruned: %+v", sum)
	}
}

// writeServer drops a server JSON tagged with pops into dir/servers/prod.
func writeServer(t *testing.T, dir, id string, pops ...string) string {
	t.Helper()
	p := filepath.Join(dir, "servers", "prod", sanitizeID(id)+".json")
	if err := os.MkdirAll(filepath.Dir(p), 0o755); err != nil {
		t.Fatal(err)
	}
	b, _ := json.Marshal(map[string]any{"id": id, "pop_ids": pops})
	if err := os.WriteFile(p, b, 0o644); err != nil {
		t.Fatal(err)
	}
	return p
}

func exists(p string) bool { _, err := os.Stat(p); return err == nil }

func TestPruneDeletesServersCPNoLongerExports(t *testing.T) {
	dir := t.TempDir()
	keep := writeServer(t, dir, "host:kept.example", "pop0")
	gone := writeServer(t, dir, "host:gone.example", "pop0")
	other := writeServer(t, dir, "host:other-pop.example", "lon9")
	b := &bundle{Servers: recordList{{"id": "host:kept.example", "pop_ids": []any{"pop0"}}}}

	sum, err := applyBundle(dir, "prod", "pop0", b, false, 10)
	if err != nil {
		t.Fatal(err)
	}
	if sum.PruneBlocked || sum.Removed["servers"] != 1 || len(sum.RemovedIDs) != 1 || sum.RemovedIDs[0] != "host:gone.example" {
		t.Fatalf("summary = %+v", sum)
	}
	if !exists(keep) || exists(gone) || !exists(other) {
		t.Fatalf("kept=%v gone=%v other=%v", exists(keep), exists(gone), exists(other))
	}
}

func TestMassPruneIsBlocked(t *testing.T) {
	dir := t.TempDir()
	var paths []string
	for i := 0; i < 4; i++ {
		paths = append(paths, writeServer(t, dir, fmt.Sprintf("host:s%d.example", i), "pop0"))
	}
	sum, err := applyBundle(dir, "prod", "pop0", &bundle{}, false, 3)
	if err != nil {
		t.Fatal(err)
	}
	if !sum.PruneBlocked || len(sum.PruneCandidates) != 4 || sum.Removed["servers"] != 0 {
		t.Fatalf("summary = %+v", sum)
	}
	for _, p := range paths {
		if !exists(p) {
			t.Fatalf("%s deleted despite prune_blocked", p)
		}
	}
	// -allow-mass-prune (limit -1) deletes them all.
	sum, err = applyBundle(dir, "prod", "pop0", &bundle{}, false, -1)
	if err != nil {
		t.Fatal(err)
	}
	if sum.PruneBlocked || sum.Removed["servers"] != 4 {
		t.Fatalf("summary = %+v", sum)
	}
	for _, p := range paths {
		if exists(p) {
			t.Fatalf("%s survived -allow-mass-prune", p)
		}
	}
}

func TestDryRunReportsButKeepsFiles(t *testing.T) {
	dir := t.TempDir()
	p := writeServer(t, dir, "host:gone.example", "pop0")
	sum, err := applyBundle(dir, "prod", "pop0", &bundle{}, true, 10)
	if err != nil {
		t.Fatal(err)
	}
	if sum.Removed["servers"] != 1 || !exists(p) {
		t.Fatalf("summary = %+v, exists=%v", sum, exists(p))
	}
}

func TestWafPolicyEmptyObjectsBecomeArrays(t *testing.T) {
	var rec map[string]any
	raw := `{"id":"p","ipLists":{"deny":{},"allow":["1.2.3.4"]},"signatures":{"disable":{}},"whitelist":{"user_agents":{}},"logging":{},"geo":"x"}`
	if err := json.Unmarshal([]byte(raw), &rec); err != nil {
		t.Fatal(err)
	}
	fixWafPolicyArrays(rec)
	got, _ := json.Marshal(rec)
	want := `{"geo":"x","id":"p","ipLists":{"allow":["1.2.3.4"],"deny":[]},"logging":{},"signatures":{"disable":[]},"whitelist":{"user_agents":[]}}`
	if string(got) != want {
		t.Fatalf("got  %s\nwant %s", got, want)
	}
}
