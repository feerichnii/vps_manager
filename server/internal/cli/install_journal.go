package cli

import (
	"encoding/json"
	"errors"
	"fmt"
	"os"
	"path/filepath"
	"time"

	"github.com/feerichnii/vps_manager/server/internal/apperr"
	"github.com/feerichnii/vps_manager/server/internal/fsutil"
	"github.com/feerichnii/vps_manager/server/internal/rules"
	"github.com/feerichnii/vps_manager/server/internal/units"
)

// installJournal — снимок install на диске. Пишется до изменения env, юнитов и бинарей, удаляется
// после успеха или завершённого отката. В снимке есть env с секретами, поэтому файл только для root.
// Если install оборвался (kill, перезагрузка), следующая изменяющая команда находит файл под
// блокировкой и возвращает всё, что в нём, прежде чем делать своё.
type installJournal struct {
	Version   int                  `json:"version"`
	StartedAt time.Time            `json:"started_at"`
	Role      rules.Role           `json:"role"`
	Files     []installJournalFile `json:"files"`
	Links     []installJournalLink `json:"links"`
	Unit      installJournalUnit   `json:"unit"`
}

type installJournalFile struct {
	Path     string `json:"path"`
	Data     []byte `json:"data,omitempty"` // base64 в JSON
	Mode     uint32 `json:"mode"`
	Exists   bool   `json:"exists"`
	IsDir    bool   `json:"is_dir,omitempty"`
	UID      int    `json:"uid"`
	GID      int    `json:"gid"`
	HasOwner bool   `json:"has_owner"`
}

type installJournalLink struct {
	Path   string `json:"path"`
	Target string `json:"target,omitempty"`
	Exists bool   `json:"exists"`
}

type installJournalUnit struct {
	Enabled bool `json:"enabled"`
	Active  bool `json:"active"`
	Known   bool `json:"known"`
	Absent  bool `json:"absent"`
}

func (c *Context) installJournalPath() string {
	return filepath.Join(c.Paths.Etc(), "install-journal.json")
}

func (s *installSnapshot) journal(role rules.Role, now time.Time) installJournal {
	j := installJournal{Version: 1, StartedAt: now.UTC(), Role: role}
	for _, f := range s.files {
		j.Files = append(j.Files, installJournalFile{
			Path: f.path, Data: f.data, Mode: uint32(f.mode), Exists: f.exists, IsDir: f.isDir,
			UID: f.uid, GID: f.gid, HasOwner: f.hasOwner,
		})
	}
	for _, l := range s.links {
		j.Links = append(j.Links, installJournalLink{Path: l.path, Target: l.target, Exists: l.exists})
	}
	j.Unit = installJournalUnit{Enabled: s.unitEnabled, Active: s.unitActive, Known: s.unitKnown, Absent: s.unitAbsent}
	return j
}

func (j installJournal) snapshot() *installSnapshot {
	s := &installSnapshot{
		unitEnabled: j.Unit.Enabled, unitActive: j.Unit.Active, unitKnown: j.Unit.Known, unitAbsent: j.Unit.Absent,
	}
	for _, f := range j.Files {
		s.files = append(s.files, snapshotFile{
			path: f.Path, data: f.Data, mode: os.FileMode(f.Mode), exists: f.Exists, isDir: f.IsDir,
			uid: f.UID, gid: f.GID, hasOwner: f.HasOwner,
		})
	}
	for _, l := range j.Links {
		s.links = append(s.links, snapshotLink{path: l.Path, target: l.Target, exists: l.Exists})
	}
	return s
}

// writeInstallJournal записывает снимок на диск (0600 root) и синхронизирует каталог: после возврата
// обрыв в любой точке install восстановим.
func (c *Context) writeInstallJournal(s *installSnapshot, role rules.Role) error {
	data, err := json.MarshalIndent(s.journal(role, time.Now()), "", "  ")
	if err != nil {
		return err
	}
	if err := fsutil.WriteFileAtomic(c.installJournalPath(), append(data, '\n'), 0o600, ""); err != nil {
		return err
	}
	return fsutil.SyncDir(filepath.Dir(c.installJournalPath()))
}

// closeInstallJournal удаляет снимок: install завершён или откатан целиком.
func (c *Context) closeInstallJournal() error {
	if err := os.Remove(c.installJournalPath()); err != nil && !errors.Is(err, os.ErrNotExist) {
		return err
	}
	return fsutil.SyncDir(filepath.Dir(c.installJournalPath()))
}

// readInstallJournal: nil, nil — журнала нет.
func (c *Context) readInstallJournal() (*installJournal, error) {
	data, err := os.ReadFile(c.installJournalPath())
	if errors.Is(err, os.ErrNotExist) {
		return nil, nil
	}
	if err != nil {
		return nil, err
	}
	var j installJournal
	if err := json.Unmarshal(data, &j); err != nil {
		return nil, fmt.Errorf("%s не разбирается: %w", c.show(c.installJournalPath()), err)
	}
	return &j, nil
}

// recoverInterruptedInstall вызывается под блокировкой перед любой мутацией. Нашёлся журнал — install
// оборвался: возвращаем файлы, ссылки, юниты и службу, затем закрываем журнал. Неудача — recovery_required,
// журнал остаётся для следующей попытки. restored — снимок только что возвращён.
func (c *Context) recoverInterruptedInstall() (restored bool, err error) {
	j, err := c.readInstallJournal()
	if err != nil {
		return false, apperr.Wrap(apperr.RecoveryRequired, "журнал прерванного install не читается; разберите вручную (docs/RECOVERY.md)", err)
	}
	if j == nil {
		return false, nil
	}
	if err := c.checkInstallJournal(j); err != nil {
		return false, apperr.Wrap(apperr.RecoveryRequired, "журнал прерванного install не принимается; разберите вручную (docs/RECOVERY.md)", err)
	}
	if err := c.restoreInstallSnapshot(j.snapshot(), j.Role); err != nil {
		return false, apperr.New(apperr.RecoveryRequired, "install был прерван, и вернуть прежнее состояние не удалось").
			WithDetail(err.Error())
	}
	if err := c.closeInstallJournal(); err != nil {
		return false, apperr.Wrap(apperr.RecoveryRequired, "прежнее состояние возвращено, но журнал install не закрыт", err)
	}
	return true, nil
}

// checkInstallJournal не даёт повреждённому снимку записать посторонние пути.
func (c *Context) checkInstallJournal(j *installJournal) error {
	if j.Version != 1 {
		return fmt.Errorf("версия журнала %d не поддерживается", j.Version)
	}
	if j.Role != rules.RoleIngress && j.Role != rules.RoleEgress {
		return fmt.Errorf("роль журнала %q неизвестна", j.Role)
	}
	wantFiles := []string{c.Paths.Env(), c.Paths.Node(), c.Paths.Rules(), c.Paths.Mihomo(), filepath.Join(c.Paths.Systemd(), units.MihomoName)}
	if j.Role == rules.RoleIngress {
		wantFiles = append(wantFiles, filepath.Join(c.Paths.Systemd(), units.LinkName))
	}
	if len(j.Files) != len(wantFiles) {
		return fmt.Errorf("в журнале %d файлов, ожидалось %d", len(j.Files), len(wantFiles))
	}
	for i, path := range wantFiles {
		if j.Files[i].Path != path {
			return fmt.Errorf("файл журнала %s не из снимка install", c.show(j.Files[i].Path))
		}
	}
	wantLinks := []string{c.Paths.Current(), c.Paths.BinLink()}
	if len(j.Links) != len(wantLinks) {
		return fmt.Errorf("в журнале %d ссылок, ожидалось %d", len(j.Links), len(wantLinks))
	}
	for i, path := range wantLinks {
		if j.Links[i].Path != path {
			return fmt.Errorf("ссылка журнала %s не из снимка install", c.show(j.Links[i].Path))
		}
	}
	return nil
}
