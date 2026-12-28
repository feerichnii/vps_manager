package cli

import (
	"crypto/sha256"
	"encoding/hex"
	"fmt"
	"os"
	"path/filepath"
	"strings"
	"testing"

	"github.com/feerichnii/vps_manager/server/internal/paths"
)

func shaOf(t *testing.T, path string) string {
	t.Helper()
	data, err := os.ReadFile(path)
	if err != nil {
		t.Fatal(err)
	}
	sum := sha256.Sum256(data)
	return hex.EncodeToString(sum[:])
}

func TestVersionReportsInstalledBinaryDigests(t *testing.T) {
	e := newInstallEnv(t)
	rel := makeRelease(t, 1, "v1.19.2", true)
	if code, out := run(t, e.root, "install", "--role", "ingress", "--release-dir", rel, "--socks-port", fmt.Sprint(e.port)); code != 0 {
		t.Fatal(out)
	}
	_, out := run(t, e.root, "version", "--json")
	p := paths.Paths{Root: e.root}
	if !strings.Contains(out, `"rulesd_sha256": "`+shaOf(t, filepath.Join(p.Current(), "rulesd"))+`"`) ||
		!strings.Contains(out, `"mihomo_sha256": "`+shaOf(t, p.MihomoBin())+`"`) {
		t.Fatalf("version: %s", out)
	}
}

func TestInstallRejectsDigestMismatchBeforeRunningBinaries(t *testing.T) {
	e := newInstallEnv(t)
	rel := makeRelease(t, 1, "v1.19.2", true)
	marker := filepath.Join(t.TempDir(), "ran")
	// Если бинарник запустят, появится маркер.
	writeFile(t, filepath.Join(rel, "mihomo"), "#!/bin/sh\ntouch "+marker+"\necho 'Mihomo Meta v1.19.2 linux amd64'\n", 0o755)
	code, out := run(t, e.root, "install", "--role", "egress", "--release-dir", rel,
		"--rulesd-sha256", shaOf(t, filepath.Join(rel, "rulesd")),
		"--mihomo-sha256", strings.Repeat("0", 64))
	if code == 0 || decodeError(t, out)["code"] != "validation" {
		t.Fatalf("код %d: %s", code, out)
	}
	if _, err := os.Stat(marker); err == nil {
		t.Fatal("mihomo с чужим digest был запущен")
	}
	if _, err := os.Stat(paths.Paths{Root: e.root}.Current()); !os.IsNotExist(err) {
		t.Fatal("релиз переключён при несовпадении digest")
	}
}
