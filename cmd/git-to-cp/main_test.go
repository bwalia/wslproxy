package main

import (
	"encoding/json"
	"os"
	"path/filepath"
	"sort"
	"testing"
)

type fakeCP struct {
	ids      map[string][]string // kind -> ids on the CP
	imported map[string][]string
	deleted  map[string][]string
	calls    []string
}

func newFake(servers, rules []string) *fakeCP {
	return &fakeCP{ids: map[string][]string{"servers": servers, "rules": rules},
		imported: map[string][]string{}, deleted: map[string][]string{}}
}

func (f *fakeCP) list(kind, env string) ([]string, error) { return f.ids[kind], nil }
func (f *fakeCP) importBatch(kind, env string, recs []json.RawMessage) error {
	f.calls = append(f.calls, "import "+kind)
	for _, r := range recs {
		var m map[string]any
		_ = json.Unmarshal(r, &m)
		f.imported[kind] = append(f.imported[kind], m["id"].(string))
	}
	return nil
}
func (f *fakeCP) deleteIDs(kind, env string, ids []string) error {
	f.calls = append(f.calls, "delete "+kind)
	f.deleted[kind] = append(f.deleted[kind], ids...)
	return nil
}

func writeRec(t *testing.T, dir, kind, id string, extra map[string]any) {
	t.Helper()
	rec := map[string]any{"id": id, "profile_id": "prod"}
	for k, v := range extra {
		rec[k] = v
	}
	p := filepath.Join(dir, kind, "prod", id+".json")
	if err := os.MkdirAll(filepath.Dir(p), 0o755); err != nil {
		t.Fatal(err)
	}
	b, _ := json.Marshal(rec)
	if err := os.WriteFile(p, b, 0o644); err != nil {
		t.Fatal(err)
	}
}

func opts(dir string) options {
	return options{env: "prod", dataDir: dir, maxDelete: 10, batchCount: 2, batchBytes: 1 << 20}
}

func TestReconcileImportsAllAndDeletesCPOnly(t *testing.T) {
	dir := t.TempDir()
	writeRec(t, dir, "rules", "r1", nil)
	writeRec(t, dir, "servers", "host:a", map[string]any{"rules": []string{"r1"}})
	writeRec(t, dir, "servers", "host:b", nil)
	writeRec(t, dir, "servers", "host:c", nil)
	cp := newFake([]string{"host:a", "host:gone"}, []string{"r1", "r-gone"})

	sum, err := run(cp, opts(dir))
	if err != nil {
		t.Fatal(err)
	}
	if sum.DeleteBlocked {
		t.Fatal("unexpected delete stop")
	}
	got := cp.imported["servers"]
	sort.Strings(got)
	if len(got) != 3 || got[0] != "host:a" || got[2] != "host:c" {
		t.Fatalf("imported servers = %v", got)
	}
	if len(cp.deleted["servers"]) != 1 || cp.deleted["servers"][0] != "host:gone" ||
		len(cp.deleted["rules"]) != 1 || cp.deleted["rules"][0] != "r-gone" {
		t.Fatalf("deleted = %v", cp.deleted)
	}
	// Order: rules imported before servers; servers deleted before rules.
	want := []string{"import rules", "import servers", "import servers", "delete servers", "delete rules"}
	if len(cp.calls) != len(want) {
		t.Fatalf("calls = %v, want %v", cp.calls, want)
	}
	for i := range want {
		if cp.calls[i] != want[i] {
			t.Fatalf("calls = %v, want %v", cp.calls, want)
		}
	}
}

func TestMassDeleteStopDeletesNothing(t *testing.T) {
	dir := t.TempDir()
	writeRec(t, dir, "rules", "r1", nil)
	writeRec(t, dir, "servers", "host:a", nil)
	var extra []string
	for _, id := range []string{"host:1", "host:2", "host:3", "host:4"} {
		extra = append(extra, id)
	}
	cp := newFake(append([]string{"host:a"}, extra...), []string{"r1", "r-gone"})
	o := opts(dir)
	o.maxDelete = 3

	sum, err := run(cp, o)
	if err != nil {
		t.Fatal(err)
	}
	if !sum.DeleteBlocked || len(cp.deleted) != 0 {
		t.Fatalf("blocked=%v deleted=%v", sum.DeleteBlocked, cp.deleted)
	}
	// Imports still happen: git still wins on every record it has.
	if len(cp.imported["servers"]) != 1 {
		t.Fatalf("imports should still run: %v", cp.imported)
	}

	o.allowMassDelete = true
	cp2 := newFake(append([]string{"host:a"}, extra...), []string{"r1"})
	sum, err = run(cp2, o)
	if err != nil || sum.DeleteBlocked || len(cp2.deleted["servers"]) != 4 {
		t.Fatalf("allow-mass-delete: err=%v sum=%+v deleted=%v", err, sum, cp2.deleted)
	}
}

func TestDryRunWritesNothing(t *testing.T) {
	dir := t.TempDir()
	writeRec(t, dir, "rules", "r1", nil)
	writeRec(t, dir, "servers", "host:a", nil)
	cp := newFake([]string{"host:gone"}, nil)
	o := opts(dir)
	o.dryRun = true
	sum, err := run(cp, o)
	if err != nil {
		t.Fatal(err)
	}
	if len(cp.calls) != 0 {
		t.Fatalf("dry run made calls: %v", cp.calls)
	}
	if sum.Kinds[1].Imported != 1 || len(sum.Kinds[1].Deleted) != 1 {
		t.Fatalf("plan = %+v", sum.Kinds)
	}
}

func TestEmptyTreeRefused(t *testing.T) {
	dir := t.TempDir()
	writeRec(t, dir, "rules", "r1", nil)
	cp := newFake([]string{"host:a"}, []string{"r1"})
	if _, err := run(cp, opts(dir)); err == nil {
		t.Fatal("an empty servers tree must not reconcile (it would delete every CP server)")
	}
	if len(cp.calls) != 0 {
		t.Fatalf("calls = %v", cp.calls)
	}
}

func TestLoadGitChecks(t *testing.T) {
	dir := t.TempDir()
	writeRec(t, dir, "servers", "host:a", map[string]any{"profile_id": ""})
	recs, err := loadGit(dir, "servers", "prod")
	if err != nil {
		t.Fatal(err)
	}
	var m map[string]any
	_ = json.Unmarshal(recs["host:a"], &m)
	if m["profile_id"] != "prod" {
		t.Fatalf("missing profile_id should default to env, got %v", m["profile_id"])
	}
	writeRec(t, dir, "servers", "host:b", map[string]any{"profile_id": "int"})
	if _, err := loadGit(dir, "servers", "prod"); err == nil {
		t.Fatal("profile_id/dir mismatch must be an error")
	}
	// Editor droppings and the conf/ subdir are ignored.
	d2 := t.TempDir()
	writeRec(t, d2, "servers", "host:a", nil)
	_ = os.WriteFile(filepath.Join(d2, "servers", "prod", "host:a.json.123.2026~"), []byte("{"), 0o644)
	_ = os.MkdirAll(filepath.Join(d2, "servers", "prod", "conf"), 0o755)
	if recs, err := loadGit(d2, "servers", "prod"); err != nil || len(recs) != 1 {
		t.Fatalf("recs=%d err=%v", len(recs), err)
	}
}
