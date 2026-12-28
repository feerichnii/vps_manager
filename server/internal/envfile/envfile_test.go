package envfile

import (
	"errors"
	"os"
	"path/filepath"
	"strings"
	"testing"
)

func TestParseStrictAcceptsValidFile(t *testing.T) {
	m, err := ParseStrict("# comment\n\nexport A=1\nB=\"two words\"\n_C='x'\n")

	if err != nil {
		t.Fatal(err)
	}
	if m["A"] != "1" || m["B"] != "two words" || m["_C"] != "x" {
		t.Fatalf("%v", m)
	}
}

func TestParseStrictRejectsMalformedLineWithoutLeakingIt(t *testing.T) {
	for _, src := range []string{
		"A=1\nhttp://user:hunter2@proxy\n",
		"A=1\n1BAD=hunter2\n",
		"A=1\nBAD KEY=hunter2\n",
	} {
		_, err := ParseStrict(src)

		var se *SyntaxError
		if !errors.As(err, &se) || se.Line != 2 {
			t.Fatalf("%q: err = %v, want SyntaxError at line 2", src, err)
		}
		if strings.Contains(err.Error(), "hunter2") {
			t.Fatalf("ошибка раскрывает содержимое строки: %v", err)
		}
	}
}

func TestLoadMissingFileIsAnError(t *testing.T) {
	_, err := Load(filepath.Join(t.TempDir(), "env"))

	if !errors.Is(err, os.ErrNotExist) {
		t.Fatalf("err = %v, want ErrNotExist", err)
	}
}

func TestLoadMalformedFileIsAnError(t *testing.T) {
	path := filepath.Join(t.TempDir(), "env")
	if err := os.WriteFile(path, []byte("MIHOMO_SECRET=x\ngarbage\n"), 0o600); err != nil {
		t.Fatal(err)
	}

	m, err := Load(path)

	if err == nil || m != nil {
		t.Fatalf("m = %v, err = %v: повреждённый env принят", m, err)
	}
}

func TestGetterWithoutFallbackIgnoresProcessEnv(t *testing.T) {
	t.Setenv("PROXY_URL", "http://from-process")

	get := Getter(map[string]string{}, nil)

	if v := get("PROXY_URL"); v != "" {
		t.Fatalf("значение из окружения процесса: %q", v)
	}
}
