package main

import (
	"os"
	"testing"
)

// The repo's own data must load: a bad record fails CI here rather than
// failing the sync against the CP.
func TestRealRepoDataLoads(t *testing.T) {
	if _, err := os.Stat("../../data"); err != nil {
		t.Skip("no repo data dir")
	}
	for _, k := range kinds {
		recs, err := loadGit("../../data", k, "prod")
		if err != nil {
			t.Fatalf("%s: %v", k, err)
		}
		if len(recs) == 0 {
			t.Fatalf("no prod %s in the repo", k)
		}
	}
}
