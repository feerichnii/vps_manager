package fsutil

import (
	"context"
	"errors"
	"os"
	"path/filepath"
	"syscall"
	"testing"
	"time"
)

var errInjected = errors.New("injected")

// faultyFile — настоящий временный файл, у которого можно сломать отдельный шаг.
type faultyFile struct {
	*os.File
	failWrite, failSync, failChown bool
	chownGID                       *int
}

func (f *faultyFile) Write(b []byte) (int, error) {
	if f.failWrite {
		return 0, errInjected
	}
	return f.File.Write(b)
}

func (f *faultyFile) Sync() error {
	if f.failSync {
		return errInjected
	}
	return f.File.Sync()
}

func (f *faultyFile) Chown(uid, gid int) error {
	if f.failChown {
		return errInjected
	}
	if f.chownGID != nil {
		*f.chownGID = gid
	}
	return nil
}

// withOps подменяет системные вызовы на время теста.
func withOps(t *testing.T, edit func()) {
	t.Helper()
	saved := ops
	t.Cleanup(func() { ops = saved })
	edit()
}

// asRoot — мы «root», группа selfvpn существует с gid 4242.
func asRoot() {
	ops.geteuid = func() int { return 0 }
	ops.lookupGroup = func(name string) (int, error) {
		if name == "selfvpn" {
			return 4242, nil
		}
		return 0, errors.New("unknown group " + name)
	}
}

func fixture(t *testing.T) (dir, path string) {
	t.Helper()
	dir = t.TempDir()
	path = filepath.Join(dir, "mihomo.yaml")
	if err := os.WriteFile(path, []byte("old\n"), 0o640); err != nil {
		t.Fatal(err)
	}
	return dir, path
}

func assertContent(t *testing.T, path, want string) {
	t.Helper()
	got, err := os.ReadFile(path)
	if err != nil {
		t.Fatal(err)
	}
	if string(got) != want {
		t.Fatalf("%s = %q, want %q", filepath.Base(path), got, want)
	}
}

// assertNoTemp — после операции в каталоге нет временных файлов.
func assertNoTemp(t *testing.T, dir string) {
	t.Helper()
	entries, err := os.ReadDir(dir)
	if err != nil {
		t.Fatal(err)
	}
	for _, e := range entries {
		if e.Name() != "mihomo.yaml" {
			t.Fatalf("остался посторонний файл %s", e.Name())
		}
	}
}

func TestWriteFileAtomicFailureBeforeRenameKeepsOldFile(t *testing.T) {
	cases := map[string]func(f *faultyFile){
		"write": func(f *faultyFile) { f.failWrite = true },
		"sync":  func(f *faultyFile) { f.failSync = true },
		"chown": func(f *faultyFile) { f.failChown = true },
	}
	for name, breakStep := range cases {
		t.Run(name, func(t *testing.T) {
			dir, path := fixture(t)
			withOps(t, func() {
				asRoot()
				ops.createTemp = func(dir, pattern string) (file, error) {
					f, err := os.CreateTemp(dir, pattern)
					if err != nil {
						return nil, err
					}
					ff := &faultyFile{File: f}
					breakStep(ff)
					return ff, nil
				}
			})

			err := WriteFileAtomic(path, []byte("new\n"), 0o640, "selfvpn")

			if !errors.Is(err, errInjected) {
				t.Fatalf("err = %v, want injected", err)
			}
			if Replaced(err) {
				t.Fatal("ошибка до rename помечена как «файл заменён»")
			}
			assertContent(t, path, "old\n")
			assertNoTemp(t, dir)
		})
	}
}

func TestWriteFileAtomicRenameFailureKeepsOldFile(t *testing.T) {
	dir, path := fixture(t)
	withOps(t, func() {
		ops.rename = func(string, string) error { return errInjected }
	})

	err := WriteFileAtomic(path, []byte("new\n"), 0o640, "")

	if !errors.Is(err, errInjected) || Replaced(err) {
		t.Fatalf("err = %v, want injected without Replaced", err)
	}
	assertContent(t, path, "old\n")
	assertNoTemp(t, dir)
}

func TestWriteFileAtomicDirSyncFailureIsUncertainDurability(t *testing.T) {
	dir, path := fixture(t)
	var synced string
	withOps(t, func() {
		ops.syncDir = func(d string) error { synced = d; return errInjected }
	})

	err := WriteFileAtomic(path, []byte("new\n"), 0o640, "")

	if !Replaced(err) || !errors.Is(err, errInjected) {
		t.Fatalf("err = %v, want DurabilityError", err)
	}
	if synced != dir {
		t.Fatalf("fsync каталога %q, want %q", synced, dir)
	}
	assertContent(t, path, "new\n")
	assertNoTemp(t, dir)
}

func TestWriteFileAtomicSyncsParentDirectory(t *testing.T) {
	dir, path := fixture(t)
	var synced []string
	withOps(t, func() {
		ops.syncDir = func(d string) error { synced = append(synced, d); return syncDir(d) }
	})

	if err := WriteFileAtomic(path, []byte("new\n"), 0o640, ""); err != nil {
		t.Fatal(err)
	}

	if len(synced) != 1 || synced[0] != dir {
		t.Fatalf("fsync каталогов = %v, want [%s]", synced, dir)
	}
	assertContent(t, path, "new\n")
}

func TestWriteFileAtomicMode0640IgnoresUmask(t *testing.T) {
	dir, path := fixture(t)
	old := syscall.Umask(0o077)
	t.Cleanup(func() { syscall.Umask(old) })

	if err := WriteFileAtomic(path, []byte("new\n"), 0o640, ""); err != nil {
		t.Fatal(err)
	}

	fi, err := os.Stat(path)
	if err != nil {
		t.Fatal(err)
	}
	if fi.Mode().Perm() != 0o640 {
		t.Fatalf("mode = %o, want 640", fi.Mode().Perm())
	}
	assertNoTemp(t, dir)
}

func TestWriteFileAtomicRootAppliesRequiredGroup(t *testing.T) {
	_, path := fixture(t)
	gid := -2
	withOps(t, func() {
		asRoot()
		ops.createTemp = func(dir, pattern string) (file, error) {
			f, err := os.CreateTemp(dir, pattern)
			return &faultyFile{File: f, chownGID: &gid}, err
		}
	})

	if err := WriteFileAtomic(path, []byte("new\n"), 0o640, "selfvpn"); err != nil {
		t.Fatal(err)
	}

	if gid != 4242 {
		t.Fatalf("gid = %d, want 4242", gid)
	}
}

func TestWriteFileAtomicRootMissingGroupFails(t *testing.T) {
	dir, path := fixture(t)
	withOps(t, asRoot)

	err := WriteFileAtomic(path, []byte("new\n"), 0o640, "nogroup-xyz")

	if err == nil {
		t.Fatal("отсутствующая обязательная группа принята молча")
	}
	assertContent(t, path, "old\n")
	assertNoTemp(t, dir)
}

func TestChownGroupRootMissingGroupFails(t *testing.T) {
	dir := t.TempDir()
	withOps(t, asRoot)

	if err := ChownGroup(dir, "nogroup-xyz"); err == nil {
		t.Fatal("ChownGroup молча проглотил отсутствие группы")
	}
}

func TestChownGroupNonRootIsNoop(t *testing.T) {
	dir := t.TempDir()
	withOps(t, func() {
		ops.geteuid = func() int { return 1000 }
		ops.chown = func(string, int, int) error { return errInjected }
	})

	if err := ChownGroup(dir, "selfvpn"); err != nil {
		t.Fatalf("не root: err = %v, want nil", err)
	}
}

func openFDs(t *testing.T) int {
	t.Helper()
	entries, err := os.ReadDir("/dev/fd")
	if err != nil {
		t.Skip("/dev/fd недоступен")
	}
	return len(entries)
}

func TestLockBusyFailsWithinDeadlineAndClosesFD(t *testing.T) {
	path := filepath.Join(t.TempDir(), ".lock")
	unlock, err := Lock(context.Background(), path)
	if err != nil {
		t.Fatal(err)
	}
	defer unlock()
	before := openFDs(t)
	ctx, cancel := context.WithTimeout(context.Background(), 150*time.Millisecond)
	defer cancel()
	start := time.Now()

	second, err := Lock(ctx, path)

	if !errors.Is(err, ErrLocked) || second != nil {
		t.Fatalf("err = %v, want ErrLocked", err)
	}
	if waited := time.Since(start); waited < 100*time.Millisecond || waited > 2*time.Second {
		t.Fatalf("ждали %v, want ≈150ms", waited)
	}
	if after := openFDs(t); after != before {
		t.Fatalf("утёк дескриптор: было %d, стало %d", before, after)
	}
}

func TestLockSecondWriterWaitsForRelease(t *testing.T) {
	path := filepath.Join(t.TempDir(), ".lock")
	unlock, err := Lock(context.Background(), path)
	if err != nil {
		t.Fatal(err)
	}
	released := make(chan time.Time, 1)
	go func() {
		time.Sleep(200 * time.Millisecond)
		released <- time.Now()
		unlock()
	}()
	ctx, cancel := context.WithTimeout(context.Background(), 5*time.Second)
	defer cancel()

	second, err := Lock(ctx, path)

	if err != nil {
		t.Fatal(err)
	}
	defer second()
	if got := time.Now(); got.Before(<-released) {
		t.Fatal("второй писатель вошёл раньше, чем первый отпустил блокировку")
	}
}

func TestStageDiscardRemovesTempAndKeepsTarget(t *testing.T) {
	dir, path := fixture(t)

	s, err := Stage(path, []byte("new\n"), 0o640, "")
	if err != nil {
		t.Fatal(err)
	}
	assertContent(t, s.Path, "new\n")
	s.Discard()

	assertContent(t, path, "old\n")
	assertNoTemp(t, dir)
}
