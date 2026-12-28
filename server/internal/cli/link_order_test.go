package cli

import (
	"fmt"
	"os"
	"strings"
	"testing"

	"github.com/feerichnii/vps_manager/server/internal/paths"
)

func addLinks(t *testing.T, root string, names ...string) {
	t.Helper()
	for i, name := range names {
		if code, out := run(t, root, "link", "add", "--name", name, "--host", fmt.Sprintf("203.0.113.%d", i+1),
			"--local-port", fmt.Sprint(listenPort(t)), "--host-key-file", hostKeyFile(t, byte(i+1)), "--group", "egress"); code != 0 {
			t.Fatalf("%s: %d %s", name, code, out)
		}
	}
}

func members(t *testing.T, root string) string {
	t.Helper()
	return strings.Join(linkNode(t, root).Find("egress").Members, ",")
}

func TestLinkOrder(t *testing.T) {
	e := installRole(t, "ingress")
	addLinks(t, e.root, "egress-1", "egress-2", "egress-3")
	if code, out := run(t, e.root, "apply"); code != 0 {
		t.Fatal(out)
	}

	// повторный link add в другом порядке группу не переставляет — для этого и нужна команда
	addLinks(t, e.root, "egress-2", "egress-1")
	if got := members(t, e.root); got != "egress-1,egress-2,egress-3" {
		t.Fatalf("после повторного add: %s", got)
	}

	code, out := run(t, e.root, "link", "order", "--group", "egress", "--members", "egress-2,egress-1,egress-3")
	if code != 0 {
		t.Fatal(out)
	}
	if got := members(t, e.root); got != "egress-2,egress-1,egress-3" {
		t.Fatalf("порядок: %s", got)
	}
	if _, out := run(t, e.root, "diff"); !strings.Contains(out, `"pending": true`) {
		t.Errorf("новый порядок должен ждать apply: %s", out)
	}
	if code, out := run(t, e.root, "apply"); code != 0 {
		t.Fatal(out)
	}
	cfg, _ := os.ReadFile(paths.Paths{Root: e.root}.Mihomo())
	group := string(cfg)[strings.Index(string(cfg), "proxy-groups"):]
	if a, b := strings.Index(group, "egress-2"), strings.Index(group, "egress-1"); a < 0 || b < 0 || a > b {
		t.Fatalf("в mihomo.yaml первым должен быть egress-2:\n%s", group)
	}

	// тот же порядок — без изменений; неуказанные участники остаются в конце
	_, out = run(t, e.root, "link", "order", "--group", "egress", "--members", "egress-2,egress-1,egress-3")
	if !strings.Contains(out, `"changed": false`) {
		t.Errorf("повтор: %s", out)
	}
	if code, out := run(t, e.root, "link", "order", "--group", "egress", "--members", "egress-3"); code != 0 {
		t.Fatal(out)
	}
	if got := members(t, e.root); got != "egress-3,egress-2,egress-1" {
		t.Fatalf("частичный список: %s", got)
	}
}

func TestLinkOrderGolden(t *testing.T) {
	e := installRole(t, "ingress")
	addLinks(t, e.root, "egress-1", "egress-2")
	code, out := run(t, e.root, "link", "order", "--group", "egress", "--members", "egress-2,egress-1")
	if code != 0 {
		t.Fatal(out)
	}
	goldenNorm(t, "link_order", out)
}

func TestLinkOrderRejects(t *testing.T) {
	e := installRole(t, "ingress")
	addLinks(t, e.root, "egress-1", "egress-2")
	for name, args := range map[string][]string{
		"нет участника":   {"--group", "egress", "--members", "egress-1,egress-9"},
		"повтор":          {"--group", "egress", "--members", "egress-1,egress-1"},
		"пустое имя":      {"--group", "egress", "--members", "egress-1,"},
		"нет группы":      {"--group", "other", "--members", "egress-1"},
		"не группа":       {"--group", "egress-1", "--members", "egress-1"},
		"без участников":  {"--group", "egress"},
		"лишний аргумент": {"--group", "egress", "--members", "egress-1", "x"},
	} {
		code, out := run(t, e.root, append([]string{"link", "order"}, args...)...)
		if code == 0 || decodeError(t, out)["code"] != "validation" {
			t.Errorf("%s: код %d: %s", name, code, out)
		}
	}
	if got := members(t, e.root); got != "egress-1,egress-2" {
		t.Errorf("отказ не должен менять порядок: %s", got)
	}
	eg := installRole(t, "egress")
	if code, out := run(t, eg.root, "link", "order", "--group", "egress", "--members", "egress-1"); code == 0 || decodeError(t, out)["code"] != "validation" {
		t.Errorf("на egress: %d %s", code, out)
	}
}
