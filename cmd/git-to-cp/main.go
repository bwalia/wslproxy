// Command git-to-cp makes the control plane (cp.pop0.uk) hold exactly the
// servers and rules in this repo's data/ tree. wslproxy `main` is the source
// of truth; the CP publishes what it holds to every POP.
//
// Each run is a full reconcile, so it also heals drift:
//   - every git record is imported verbatim (POST /api/projects/import, which
//     stores it through Repo.save as-is: no re-encoding, no nginx reload);
//   - every CP record that git does not have is deleted (bulk DELETE), unless
//     that is more than -max-delete records, in which case nothing is deleted
//     and the run exits 3. A mass delete almost always means git is missing
//     data (a bad merge, a partial checkout), not that the hosts were retired.
//
// Rules are imported before servers (servers reference rules) and servers are
// deleted before rules.
//
// The CP refuses config writes without the sync token when CONFIG_WRITE_LOCK
// is on (api/config_write_lock.lua); pass it with -sync-token.
//
//	CP_TOKEN=<jwt> CONFIG_SYNC_TOKEN=<tok> go run ./cmd/git-to-cp -env prod -dry-run
package main

import (
	"bytes"
	"encoding/json"
	"errors"
	"flag"
	"fmt"
	"io"
	"net/http"
	"net/url"
	"os"
	"path/filepath"
	"sort"
	"strings"
	"time"
)

// Record kinds reconciled, in import order.
var kinds = []string{"rules", "servers"}

type options struct {
	cpURL, token, syncToken, env, dataDir string
	dryRun, allowMassDelete               bool
	maxDelete, batchCount, batchBytes     int
	timeout                               time.Duration
}

type kindPlan struct {
	Kind     string   `json:"kind"`
	InGit    int      `json:"in_git"`
	OnCP     int      `json:"on_cp"`
	Imported int      `json:"imported"`
	Deleted  []string `json:"deleted"`
	// Delete candidates when the -max-delete stop tripped.
	DeleteBlocked []string `json:"delete_blocked,omitempty"`
}

type summary struct {
	Env           string     `json:"env"`
	DryRun        bool       `json:"dry_run"`
	MaxDelete     int        `json:"max_delete"`
	DeleteBlocked bool       `json:"delete_blocked"`
	Kinds         []kindPlan `json:"kinds"`
}

func main() {
	var o options
	flag.StringVar(&o.cpURL, "cp-url", envOr("CP_URL", "https://cp.pop0.uk"), "Control plane base URL")
	flag.StringVar(&o.token, "token", os.Getenv("CP_TOKEN"), "Bearer JWT for the CP admin API")
	flag.StringVar(&o.syncToken, "sync-token", os.Getenv("CONFIG_SYNC_TOKEN"), "Sent as X-WSL-Config-Sync (CP write lock)")
	flag.StringVar(&o.env, "env", "prod", "env_profile / data/<kind>/<env>/")
	flag.StringVar(&o.dataDir, "data-dir", "data", "Repo data directory")
	flag.BoolVar(&o.dryRun, "dry-run", false, "Plan only: read the CP, write nothing")
	flag.IntVar(&o.maxDelete, "max-delete", 10, "Most CP records one run may delete (per kind); above this none are deleted")
	flag.BoolVar(&o.allowMassDelete, "allow-mass-delete", false, "Delete every CP record git lacks, however many")
	flag.IntVar(&o.batchCount, "batch", 50, "Records per import request")
	flag.IntVar(&o.batchBytes, "batch-bytes", 2<<20, "Max body bytes per import request")
	flag.DurationVar(&o.timeout, "timeout", 120*time.Second, "HTTP timeout per request")
	flag.Parse()
	if o.token == "" {
		fatalf("-token or CP_TOKEN is required")
	}

	cp := &client{base: strings.TrimRight(o.cpURL, "/"), token: o.token, syncToken: o.syncToken,
		http: &http.Client{Timeout: o.timeout}}
	sum, err := run(cp, o)
	enc := json.NewEncoder(os.Stdout)
	enc.SetIndent("", "  ")
	if sum != nil {
		_ = enc.Encode(sum)
	}
	if err != nil {
		fatalf("%v", err)
	}
	if sum.DeleteBlocked {
		fmt.Fprintf(os.Stderr, "git-to-cp: delete stop tripped (more than %d per kind); nothing deleted. "+
			"Check the list, then re-run with -allow-mass-delete if those records really should go.\n", o.maxDelete)
		os.Exit(3)
	}
}

// cpAPI is what run needs from the control plane (faked in tests).
type cpAPI interface {
	list(kind, env string) ([]string, error)
	importBatch(kind, env string, recs []json.RawMessage) error
	deleteIDs(kind, env string, ids []string) error
}

func run(cp cpAPI, o options) (*summary, error) {
	sum := &summary{Env: o.env, DryRun: o.dryRun, MaxDelete: o.maxDelete}
	limit := o.maxDelete
	if o.allowMassDelete {
		limit = -1
	}

	gitRecs := map[string]map[string]json.RawMessage{}
	cpIDs := map[string][]string{}
	plans := map[string]*kindPlan{}
	for _, k := range kinds {
		recs, err := loadGit(o.dataDir, k, o.env)
		if err != nil {
			return nil, err
		}
		if len(recs) == 0 {
			// An empty tree would delete everything on the CP. Never.
			return nil, fmt.Errorf("no %s found under %s: refusing to reconcile against an empty tree",
				k, filepath.Join(o.dataDir, k, o.env))
		}
		ids, err := cp.list(k, o.env)
		if err != nil {
			return nil, fmt.Errorf("list CP %s: %w", k, err)
		}
		gitRecs[k], cpIDs[k] = recs, ids
		p := &kindPlan{Kind: k, InGit: len(recs), OnCP: len(ids), Deleted: []string{}}
		for _, id := range ids {
			if _, ok := recs[id]; !ok {
				p.DeleteBlocked = append(p.DeleteBlocked, id)
			}
		}
		sort.Strings(p.DeleteBlocked)
		if limit >= 0 && len(p.DeleteBlocked) > limit {
			sum.DeleteBlocked = true
		}
		plans[k] = p
	}

	// Imports first, rules before servers.
	for _, k := range kinds {
		p := plans[k]
		ids := make([]string, 0, len(gitRecs[k]))
		for id := range gitRecs[k] {
			ids = append(ids, id)
		}
		sort.Strings(ids)
		var batch []json.RawMessage
		size := 0
		flush := func() error {
			if len(batch) == 0 {
				return nil
			}
			if !o.dryRun {
				if err := cp.importBatch(k, o.env, batch); err != nil {
					return fmt.Errorf("import %s: %w", k, err)
				}
			}
			p.Imported += len(batch)
			batch, size = nil, 0
			return nil
		}
		for _, id := range ids {
			rec := gitRecs[k][id]
			if len(batch) > 0 && (len(batch) >= o.batchCount || size+len(rec) > o.batchBytes) {
				if err := flush(); err != nil {
					return sum, err
				}
			}
			batch = append(batch, rec)
			size += len(rec)
		}
		if err := flush(); err != nil {
			return sum, err
		}
	}

	// Deletes: servers before rules, and only if no kind tripped the stop.
	for i := len(kinds) - 1; i >= 0; i-- {
		p := plans[kinds[i]]
		if !sum.DeleteBlocked && len(p.DeleteBlocked) > 0 {
			if !o.dryRun {
				for start := 0; start < len(p.DeleteBlocked); start += 200 {
					end := min(start+200, len(p.DeleteBlocked))
					if err := cp.deleteIDs(p.Kind, o.env, p.DeleteBlocked[start:end]); err != nil {
						return sum, fmt.Errorf("delete %s: %w", p.Kind, err)
					}
				}
			}
			p.Deleted, p.DeleteBlocked = p.DeleteBlocked, nil
		}
	}
	for _, k := range kinds {
		sum.Kinds = append(sum.Kinds, *plans[k])
	}
	return sum, nil
}

// loadGit reads data/<kind>/<env>/*.json, keyed by record id. A record's
// profile_id is set to env when missing (the import files it by profile_id).
func loadGit(dataDir, kind, env string) (map[string]json.RawMessage, error) {
	dir := filepath.Join(dataDir, kind, env)
	entries, err := os.ReadDir(dir)
	if err != nil {
		if os.IsNotExist(err) {
			return nil, nil
		}
		return nil, err
	}
	out := map[string]json.RawMessage{}
	for _, e := range entries {
		if e.IsDir() || !strings.HasSuffix(e.Name(), ".json") {
			continue
		}
		path := filepath.Join(dir, e.Name())
		raw, err := os.ReadFile(path)
		if err != nil {
			return nil, err
		}
		var rec map[string]any
		if err := json.Unmarshal(raw, &rec); err != nil {
			return nil, fmt.Errorf("%s: invalid JSON: %w", path, err)
		}
		id, _ := rec["id"].(string)
		if id == "" {
			return nil, fmt.Errorf("%s: no id", path)
		}
		if prev, dup := out[id]; dup && prev != nil {
			return nil, fmt.Errorf("%s: duplicate id %q", path, id)
		}
		if p, _ := rec["profile_id"].(string); p == "" {
			rec["profile_id"] = env
		} else if p != env {
			return nil, fmt.Errorf("%s: profile_id %q but lives in %s/%s", path, p, kind, env)
		}
		b, err := json.Marshal(rec)
		if err != nil {
			return nil, err
		}
		out[id] = b
	}
	return out, nil
}

type client struct {
	base, token, syncToken string
	http                   *http.Client
}

func (c *client) do(method, path string, q url.Values, body any) ([]byte, int, error) {
	u := c.base + "/api/" + path
	if len(q) > 0 {
		u += "?" + q.Encode()
	}
	var rd io.Reader
	if body != nil {
		b, err := json.Marshal(body)
		if err != nil {
			return nil, 0, err
		}
		rd = bytes.NewReader(b)
	}
	req, err := http.NewRequest(method, u, rd)
	if err != nil {
		return nil, 0, err
	}
	req.Header.Set("Authorization", "Bearer "+c.token)
	req.Header.Set("Accept", "application/json")
	req.Header.Set("Content-Type", "application/json")
	req.Header.Set("User-Agent", "wslproxy-git-to-cp/1.0")
	req.Header.Set("x-platform", "react-admin") // DELETE needs a mutation-allowed platform
	if c.syncToken != "" {
		req.Header.Set("X-WSL-Config-Sync", c.syncToken)
	}
	res, err := c.http.Do(req)
	if err != nil {
		return nil, 0, err
	}
	defer res.Body.Close()
	b, err := io.ReadAll(io.LimitReader(res.Body, 128<<20))
	if err != nil {
		return nil, res.StatusCode, err
	}
	if res.StatusCode/100 != 2 {
		return b, res.StatusCode, fmt.Errorf("%s /api/%s: HTTP %d: %s", method, path, res.StatusCode, truncate(string(b), 400))
	}
	return b, res.StatusCode, nil
}

func (c *client) list(kind, env string) ([]string, error) {
	const per = 500
	var ids []string
	seen := map[string]bool{}
	for page := 1; page <= 200; page++ {
		q := url.Values{}
		q.Set("pagination[page]", fmt.Sprint(page))
		q.Set("pagination[perPage]", fmt.Sprint(per))
		q.Set("filter[profile_id]", env)
		q.Set("envprofile", env)
		b, _, err := c.do(http.MethodGet, kind, q, nil)
		if err != nil {
			return nil, err
		}
		var resp struct {
			Data  json.RawMessage `json:"data"`
			Total int             `json:"total"`
		}
		if err := json.Unmarshal(b, &resp); err != nil {
			return nil, fmt.Errorf("decode list: %w", err)
		}
		var recs []map[string]any
		if t := bytes.TrimSpace(resp.Data); len(t) > 0 && t[0] == '[' {
			if err := json.Unmarshal(t, &recs); err != nil {
				return nil, fmt.Errorf("decode list data: %w", err)
			}
		}
		added := 0
		for _, r := range recs {
			id, _ := r["id"].(string)
			if id != "" && !seen[id] {
				seen[id] = true
				ids = append(ids, id)
				added++
			}
		}
		if added == 0 || len(recs) < per || (resp.Total > 0 && len(ids) >= resp.Total) {
			if resp.Total > 0 && len(ids) < resp.Total {
				return nil, fmt.Errorf("CP reports %d %s but listing returned %d: refusing to reconcile on a partial list",
					resp.Total, kind, len(ids))
			}
			return ids, nil
		}
	}
	return nil, errors.New("list: too many pages")
}

func (c *client) importBatch(kind, env string, recs []json.RawMessage) error {
	_, _, err := c.do(http.MethodPost, "projects/import", nil, map[string]any{
		"dataType":   kind,
		"envProfile": env,
		"data":       recs,
	})
	return err
}

func (c *client) deleteIDs(kind, env string, ids []string) error {
	b, code, err := c.do(http.MethodDelete, kind, nil, map[string]any{
		"ids": map[string]any{"ids": ids, "envProfile": env},
	})
	if err != nil {
		return err
	}
	if code == http.StatusMultiStatus {
		return fmt.Errorf("some deletes failed: %s", truncate(string(b), 600))
	}
	return nil
}

func envOr(k, def string) string {
	if v := os.Getenv(k); v != "" {
		return v
	}
	return def
}

func truncate(s string, n int) string {
	if len(s) <= n {
		return s
	}
	return s[:n] + "…"
}

func fatalf(format string, args ...any) {
	fmt.Fprintf(os.Stderr, "git-to-cp: "+format+"\n", args...)
	os.Exit(1)
}
