// Package fsutil — атомарная и надёжная (durable) запись файлов конфигурации.
package fsutil

import (
	"context"
	"errors"
	"fmt"
	"os"
	"os/user"
	"path/filepath"
	"strconv"
	"syscall"
	"time"
)

// file — то, что нужно от временного файла; тесты подменяют, чтобы вызвать сбой на любом шаге.
type file interface {
	Name() string
	Chmod(os.FileMode) error
	Chown(uid, gid int) error
	Write([]byte) (int, error)
	Sync() error
	Close() error
}

// ops — системные вызовы, которые подменяют тесты.
var ops = struct {
	createTemp  func(dir, pattern string) (file, error)
	rename      func(oldpath, newpath string) error
	syncDir     func(dir string) error
	lookupGroup func(name string) (int, error)
	chown       func(path string, uid, gid int) error
	geteuid     func() int
}{
	createTemp:  func(dir, pattern string) (file, error) { return os.CreateTemp(dir, pattern) },
	rename:      os.Rename,
	syncDir:     syncDir,
	lookupGroup: lookupGroup,
	chown:       os.Chown,
	geteuid:     os.Geteuid,
}

func syncDir(dir string) error {
	d, err := os.Open(dir)
	if err != nil {
		return err
	}
	defer d.Close()
	return d.Sync()
}

// SyncDir сбрасывает на диск записи каталога (новые и переименованные файлы в нём).
func SyncDir(dir string) error { return ops.syncDir(dir) }

func lookupGroup(name string) (int, error) {
	g, err := user.LookupGroup(name)
	if err != nil {
		return 0, err
	}
	return strconv.Atoi(g.Gid)
}

// DurabilityError — файл уже заменён (rename прошёл), но каталог не удалось сбросить на диск:
// изменение видно, но может не пережить сбой питания. Это не «ничего не изменилось».
type DurabilityError struct {
	Path string
	Err  error
}

func (e *DurabilityError) Error() string {
	return fmt.Sprintf("%s заменён, но не подтверждён на диске (fsync каталога: %v)", e.Path, e.Err)
}

func (e *DurabilityError) Unwrap() error { return e.Err }

// Replaced — ошибка случилась уже после замены файла.
func Replaced(err error) bool {
	var d *DurabilityError
	return errors.As(err, &d)
}

// groupID — gid обязательной группы. Не root — группа не меняется (-1, тесты и ручной запуск).
// Root, но группы нет — ошибка: файл с секретами не должен молча остаться root:root.
func groupID(group string) (int, error) {
	if group == "" || ops.geteuid() != 0 {
		return -1, nil
	}
	gid, err := ops.lookupGroup(group)
	if err != nil {
		return 0, fmt.Errorf("группа %s: %w", group, err)
	}
	return gid, nil
}

// Staged — записанный и сброшенный на диск временный файл рядом с целевым, ещё не подменивший его.
type Staged struct {
	Path   string // временный файл: его можно проверить (mihomo -t) до Commit
	target string
	done   bool
}

// Stage: временный файл в том же каталоге → права и группа → запись → fsync → close.
// Целевой файл не трогается. При ошибке временный файл удаляется.
func Stage(path string, data []byte, mode os.FileMode, group string) (*Staged, error) {
	dir := filepath.Dir(path)
	if err := os.MkdirAll(dir, 0o755); err != nil {
		return nil, err
	}
	gid, err := groupID(group)
	if err != nil {
		return nil, err
	}
	tmp, err := ops.createTemp(dir, ".tmp-*"+filepath.Ext(path))
	if err != nil {
		return nil, err
	}
	name := tmp.Name()
	fail := func(step string, err error) (*Staged, error) {
		tmp.Close()
		os.Remove(name)
		return nil, fmt.Errorf("%s %s: %w", step, filepath.Base(path), err)
	}
	if err := tmp.Chmod(mode); err != nil {
		return fail("chmod", err)
	}
	if gid >= 0 {
		if err := tmp.Chown(-1, gid); err != nil {
			return fail("chown", err)
		}
	}
	if _, err := tmp.Write(data); err != nil {
		return fail("запись", err)
	}
	if err := tmp.Sync(); err != nil {
		return fail("fsync", err)
	}
	if err := tmp.Close(); err != nil {
		os.Remove(name)
		return nil, fmt.Errorf("close %s: %w", filepath.Base(path), err)
	}
	return &Staged{Path: name, target: path}, nil
}

// Commit подменяет целевой файл и сбрасывает каталог. Ошибка rename — целевой файл прежний;
// ошибка fsync каталога — *DurabilityError (файл уже новый).
func (s *Staged) Commit() error {
	if err := ops.rename(s.Path, s.target); err != nil {
		s.Discard()
		return err
	}
	s.done = true
	if err := ops.syncDir(filepath.Dir(s.target)); err != nil {
		return &DurabilityError{Path: s.target, Err: err}
	}
	return nil
}

// Discard удаляет временный файл, если он ещё не подменил целевой. Безопасно вызывать после Commit.
func (s *Staged) Discard() {
	if s == nil || s.done {
		return
	}
	s.done = true
	os.Remove(s.Path)
}

// WriteFileAtomic атомарно и надёжно заменяет path: читатель никогда не увидит наполовину записанный
// файл, а после успешного возврата замена переживает сбой питания. group обязательна для root.
func WriteFileAtomic(path string, data []byte, mode os.FileMode, group string) error {
	s, err := Stage(path, data, mode, group)
	if err != nil {
		return err
	}
	return s.Commit()
}

// ChownGroup отдаёт путь (обычно каталог) группе; для root отсутствие группы — ошибка.
func ChownGroup(path, group string) error {
	gid, err := groupID(group)
	if err != nil || gid < 0 {
		return err
	}
	return ops.chown(path, -1, gid)
}

// ErrLocked — блокировку держит другой процесс дольше, чем разрешал ctx.
var ErrLocked = errors.New("блокировка занята другим процессом")

// lockRetry — пауза между попытками взять занятую блокировку.
const lockRetry = 50 * time.Millisecond

// Lock берёт эксклюзивную advisory-блокировку на файл path (создаёт его) без бесконечного
// ожидания: пробует LOCK_NB, пока не истечёт ctx, и тогда возвращает ErrLocked.
// Возвращает функцию снятия; при любой ошибке файл закрыт.
func Lock(ctx context.Context, path string) (func(), error) {
	if err := os.MkdirAll(filepath.Dir(path), 0o755); err != nil {
		return nil, err
	}
	f, err := os.OpenFile(path, os.O_CREATE|os.O_RDWR, 0o600)
	if err != nil {
		return nil, err
	}
	for {
		err := syscall.Flock(int(f.Fd()), syscall.LOCK_EX|syscall.LOCK_NB)
		if err == nil {
			break
		}
		if !errors.Is(err, syscall.EWOULDBLOCK) && !errors.Is(err, syscall.EINTR) {
			f.Close()
			return nil, err
		}
		select {
		case <-ctx.Done():
			f.Close()
			return nil, ErrLocked
		case <-time.After(lockRetry):
		}
	}
	return func() {
		_ = syscall.Flock(int(f.Fd()), syscall.LOCK_UN)
		f.Close()
	}, nil
}
