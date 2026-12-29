package apply

import (
	"errors"
	"os"
	"path/filepath"
	"testing"

	"github.com/feerichnii/vps_manager/server/internal/apperr"
)

// rollback набора: rules.yaml записывается в той же транзакции, что и конфиг mihomo.
func TestRulesFileWrittenWithConfigAndRestoredOnFailure(t *testing.T) {
	cfg, rt := journalConfig(t)
	good, _ := appliedConfigs(t, cfg, rt)
	rulesPath := filepath.Join(filepath.Dir(cfg.OutPath), "rules.yaml")
	if err := os.WriteFile(rulesPath, []byte("old rules\n"), 0o600); err != nil {
		t.Fatal(err)
	}
	cfg.Rules = &FileWrite{Path: rulesPath, Data: []byte("restored rules\n")}

	// новый конфиг не поднимается (готовность только на прежнем порту): оба файла должны вернуться
	_, err := Apply(cfg, nodeOnPort(7892), rulesWith("b.example"))
	if codeOf(err) != apperr.ReloadFailedRolledBack {
		t.Fatalf("err = %v", err)
	}
	if got, _ := os.ReadFile(rulesPath); string(got) != "old rules\n" {
		t.Fatalf("rules.yaml после отката: %q", got)
	}
	if got, _ := os.ReadFile(cfg.OutPath); string(got) != string(good) {
		t.Fatal("конфиг mihomo не возвращён")
	}

	// успех: новый набор на диске, снимки убраны
	rt.readyPort = 7892
	res, err := Apply(cfg, nodeOnPort(7892), rulesWith("b.example"))
	if err != nil {
		t.Fatal(err)
	}
	if got, _ := os.ReadFile(rulesPath); string(got) != "restored rules\n" {
		t.Fatalf("rules.yaml после успеха: %q", got)
	}
	if _, err := os.Stat(filepath.Join(cfg.OpsDir, res.OperationID, rulesSnapshotName)); !errors.Is(err, os.ErrNotExist) {
		t.Fatal("снимок правил остался после commit")
	}
}

// Обрыв после замены конфига, но до restart: reconcile возвращает и конфиг, и rules.yaml.
func TestReconcileRestoresRulesFileAfterKill(t *testing.T) {
	cfg, rt := journalConfig(t)
	good, bad := appliedConfigs(t, cfg, rt)
	rulesPath := filepath.Join(filepath.Dir(cfg.OutPath), "rules.yaml")
	o, err := begin(cfg.OpsDir, cfg.now, good, true, true, "", nil)
	if err != nil {
		t.Fatal(err)
	}
	if err := o.prepare(good, true, true, "", &rulesSnapshot{Path: rulesPath, Prev: []byte("old rules\n"), HadPrev: true}); err != nil {
		t.Fatal(err)
	}
	for p, data := range map[string][]byte{cfg.OutPath: bad, rulesPath: []byte("new rules\n")} {
		if err := os.WriteFile(p, data, 0o600); err != nil {
			t.Fatal(err)
		}
	}
	if err := o.set(PhaseReplaced, ""); err != nil {
		t.Fatal(err)
	}

	if err := Reconcile(cfg.OpsDir, func() (Config, error) { return cfg, nil }); err != nil {
		t.Fatal(err)
	}
	if got, _ := os.ReadFile(rulesPath); string(got) != "old rules\n" {
		t.Fatalf("rules.yaml после reconcile: %q", got)
	}
	if got, _ := os.ReadFile(cfg.OutPath); string(got) != string(good) {
		t.Fatal("конфиг mihomo не возвращён")
	}
	if j := readJournal(t, cfg, o.j.ID); j.Phase != PhaseRolledBack {
		t.Fatalf("журнал %+v", j)
	}
}

// Файл правил не было: откат удаляет его, а не оставляет новый.
func TestReconcileRemovesRulesFileThatDidNotExist(t *testing.T) {
	cfg, rt := journalConfig(t)
	good, bad := appliedConfigs(t, cfg, rt)
	rulesPath := filepath.Join(filepath.Dir(cfg.OutPath), "rules.yaml")
	o, _ := begin(cfg.OpsDir, cfg.now, good, true, true, "", nil)
	if err := o.prepare(good, true, true, "", &rulesSnapshot{Path: rulesPath}); err != nil {
		t.Fatal(err)
	}
	_ = os.WriteFile(cfg.OutPath, bad, 0o600)
	_ = os.WriteFile(rulesPath, []byte("new rules\n"), 0o600)
	_ = o.set(PhaseReplaced, "")
	if err := Reconcile(cfg.OpsDir, func() (Config, error) { return cfg, nil }); err != nil {
		t.Fatal(err)
	}
	if _, err := os.Stat(rulesPath); !errors.Is(err, os.ErrNotExist) {
		t.Fatal("новый rules.yaml остался после отката")
	}
}

// Фаза в памяти меняется только после записи на диск; committed никогда не сочетается с ошибкой.
func TestJournalPhaseIsPublishedOnlyAfterDurableWrite(t *testing.T) {
	if os.Geteuid() == 0 {
		t.Skip("root обходит права на каталог")
	}
	cfg, _ := journalConfig(t)
	o, err := begin(cfg.OpsDir, cfg.now, []byte("x"), true, true, "", nil)
	if err != nil {
		t.Fatal(err)
	}
	if err := os.Chmod(o.dir, 0o500); err != nil {
		t.Fatal(err)
	}
	t.Cleanup(func() { _ = os.Chmod(o.dir, 0o700) })
	if err := o.set(PhaseCommitted, ""); err == nil {
		t.Fatal("запись должна была упасть")
	}
	if o.j.Phase != PhasePrepared {
		t.Fatalf("фаза в памяти %s, хотя на диске prepared", o.j.Phase)
	}
	_ = os.Chmod(o.dir, 0o700)
	next := o.j
	next.Error = &apperr.Error{Code: apperr.Internal, Message: "x"}
	if err := o.setJournal(next, PhaseCommitted, "p"); err != nil {
		t.Fatal(err)
	}
	if j := readJournal(t, cfg, o.j.ID); j.Phase != PhaseRecoveryRequired || j.Error == nil || len(j.Result) != 0 {
		t.Fatalf("журнал %+v", j)
	}
}
