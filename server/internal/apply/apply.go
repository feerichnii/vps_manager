// Package apply применяет правила: рендер → mihomo -t → атомарная замена конфига → reload,
// с откатом на прежний конфиг и историей применённых наборов.
package apply

import (
	"context"
	"errors"
	"fmt"
	"os"
	"os/exec"
	"path/filepath"
	"sync"
	"syscall"
	"time"

	"github.com/feerichnii/vps_manager/server/internal/apperr"
	"github.com/feerichnii/vps_manager/server/internal/fsutil"
	"github.com/feerichnii/vps_manager/server/internal/node"
	"github.com/feerichnii/vps_manager/server/internal/readiness"
	"github.com/feerichnii/vps_manager/server/internal/render"
	"github.com/feerichnii/vps_manager/server/internal/rules"
	"github.com/feerichnii/vps_manager/server/internal/system"
)

// DefaultReadyWait — сколько ждём доказанной готовности mihomo после reload.
const DefaultReadyWait = 10 * time.Second

// DefaultCheckTimeout — срок `mihomo -t`; проверка идёт до любой мутации, её можно прервать.
const DefaultCheckTimeout = 30 * time.Second

// readFile подменяют тесты, чтобы получить EACCES/EIO.
var readFile = os.ReadFile

type Config struct {
	OutPath string // куда писать конфиг mihomo
	CoreBin string // mihomo для `mihomo -t`; пусто — без проверки
	// CheckTimeout — срок `mihomo -t`; 0 — DefaultCheckTimeout.
	CheckTimeout time.Duration
	HistoryDir   string // пусто — история не ведётся
	Group        string // группа файла конфига (если мы root и она есть)
	FileMode     os.FileMode
	Getenv       func(string) string

	// Reload перезапускает mihomo; nil — конфиг пишется без перезапуска.
	Reload func() ([]byte, error)
	// Ready — проверка готовности после reload (readiness.Prober.Wait); nil — не проверять.
	// Spec берётся из самого конфига (порт, секрет controller), поэтому откат проверяет прежний
	// runtime, а не новый. Unit не заполнен. Успех — только Healthy или Degraded; иначе откат.
	Ready        func(ctx context.Context, s readiness.Spec) readiness.Report
	ReadyTimeout time.Duration // 0 — DefaultReadyWait
	// Check — одна проверка готовности без ожидания (readiness.Prober.Check) для no-op apply;
	// nil — Ready. No-op возможен только при заданном Ready: без проверки runtime перезапуск обязателен.
	Check func(ctx context.Context, s readiness.Spec) readiness.Report
	// Force — перезапустить mihomo, даже если конфиг не изменился (например, сменился бинарь).
	Force bool
	// Running — работала ли служба до операции; nil — считать, что работала, если был конфиг.
	Running func() (bool, error)
	// Stop останавливает службу, когда откат возвращает её в «не работала»; nil — не умеем.
	Stop func() ([]byte, error)

	// OpsDir — журналы операций (root-only); пусто — без журнала и восстановления после обрыва.
	OpsDir string
	// Ticket — запись операции клиента (Accept): журнал ведётся в ней, а не в новой.
	Ticket *Ticket
	// Rules — файл правил, который операция записывает вместе с конфигом mihomo (rollback набора):
	// снимок прежнего файла попадает в журнал, откат возвращает оба файла. nil — rules.yaml не трогаем.
	Rules *FileWrite

	Now func() time.Time
}

func (cfg Config) now() time.Time {
	if cfg.Now != nil {
		return cfg.Now()
	}
	return time.Now()
}

func (cfg Config) mode() os.FileMode {
	if cfg.FileMode == 0 {
		return 0o640
	}
	return cfg.FileMode
}

// FileWrite — файл, который меняется в той же транзакции, что и конфиг mihomo.
type FileWrite struct {
	Path string
	Data []byte
}

type Result struct {
	Revision     string   `json:"revision"`
	NodeRevision string   `json:"node_revision"`
	Changed      bool     `json:"changed"`
	HistoryID    string   `json:"history_id,omitempty"`
	Warnings     []string `json:"warnings"`
	Operation
}

// Operation — аддитивные поля операции (api: 1). Пустые значения не выводятся: клиент обязан
// считать их отсутствие «неизвестно», а не «всё в порядке».
type Operation struct {
	OperationID      string `json:"operation_id,omitempty"`
	RuntimeState     string `json:"runtime_state,omitempty"` // healthy | starting | degraded | down
	RecoveryRequired bool   `json:"recovery_required,omitempty"`
	// ConfigChanged — заменён ли mihomo.yaml; RuntimeRepaired — mihomo перезапущен с тем же конфигом,
	// потому что не работал. Оба false — no-op без перезапуска. Нет полей — старый сервер, неизвестно.
	ConfigChanged   *bool `json:"config_changed,omitempty"`
	RuntimeRepaired *bool `json:"runtime_repaired,omitempty"`
}

// Apply применяет узел и правила. Ошибки типизированы (*apperr.Error).
//
// Ход операции записывается в журнал (Config.OpsDir) до замены конфига; при отказе возвращается
// прежнее состояние целиком: конфиг или его отсутствие и прежний runtime, проверенный по прежнему
// конфигу. Это откат транзакции, а не набора правил: rules.yaml и node.yaml откатывает вызывающий.
func Apply(cfg Config, n *node.Node, f *rules.File) (*Result, error) {
	mode := cfg.mode()
	cfgYAML, err := render.Render(n, f, render.Options{Getenv: cfg.Getenv})
	if err != nil {
		return nil, apperr.Wrap(apperr.Validation, "конфиг не собран", err)
	}
	rev, _ := rules.Revision(f)
	nodeRev, _ := n.Revision()
	res := &Result{Revision: rev, NodeRevision: nodeRev, Warnings: []string{}}
	res.OperationID = cfg.Ticket.ID()

	// Прежний конфиг — до любой мутации: без него нечем откатиться. Нет файла — первый apply;
	// любая другая ошибка (EACCES, EIO) — состояние неизвестно, runtime не трогаем.
	prev, err := readFile(cfg.OutPath)
	hadPrev := err == nil
	if err != nil && !errors.Is(err, os.ErrNotExist) {
		return nil, apperr.Wrap(apperr.Permission, "не удалось прочитать текущий конфиг mihomo, ничего не изменено", err)
	}
	res.Changed = !hadPrev || string(prev) != string(cfgYAML)
	var rs *rulesSnapshot
	if cfg.Rules != nil {
		prevRules, err := readFile(cfg.Rules.Path)
		if err != nil && !errors.Is(err, os.ErrNotExist) {
			return nil, apperr.Wrap(apperr.Permission, "не удалось прочитать текущий файл правил, ничего не изменено", err)
		}
		rs = &rulesSnapshot{Path: cfg.Rules.Path, Prev: prevRules, HadPrev: err == nil}
	}
	repair := false
	if !res.Changed && cfg.Ready != nil && cfg.Reload != nil && !cfg.Force && !cfg.stuck() {
		// Тот же конфиг (с тем же поколением секретов): перезапуск оборвал бы соединения зря.
		r := cfg.probe(cfgYAML)
		switch {
		case r.IsConfigVerified():
			if cfg.Rules != nil {
				// Runtime не меняется, меняется только желаемое состояние; без журнала: нечего откатывать.
				if err := durable(fsutil.WriteFileAtomic(cfg.Rules.Path, cfg.Rules.Data, mode, cfg.Group)); err != nil {
					return nil, apperr.Wrap(apperr.Permission, "файл правил не записан, runtime не менялся", err).WithOperation(res.OperationID)
				}
			}
			return cfg.unchanged(res, f, r), nil
		case r.State == readiness.Unknown:
			return nil, apperr.New(apperr.Internal, "конфиг не изменился, но работу mihomo доказать нельзя; ничего не перезапущено").WithDetail(r.Problem)
		}
		repair = true
		res.Warnings = append(res.Warnings, "конфиг не подтверждён ("+r.Problem+"): выполнен перезапуск с тем же конфигом")
	}
	res.ConfigChanged, res.RuntimeRepaired = &res.Changed, &repair
	wasRunning := hadPrev
	if cfg.Running != nil {
		if wasRunning, err = cfg.Running(); err != nil {
			return nil, apperr.Wrap(apperr.Internal, "не удалось узнать состояние mihomo, ничего не изменено", err)
		}
	}

	if err := os.MkdirAll(filepath.Dir(cfg.OutPath), 0o750); err != nil {
		return nil, apperr.Wrap(apperr.Permission, "не удалось создать каталог конфига", err)
	}
	// Новый конфиг сначала во временный файл рядом (уже с правами, группой и fsync): mihomo -t
	// проверяет его, и только потом он атомарно заменяет рабочий.
	staged, err := fsutil.Stage(cfg.OutPath, cfgYAML, mode, cfg.Group)
	if err != nil {
		return nil, apperr.Wrap(apperr.Permission, "не удалось записать временный конфиг", err)
	}
	defer staged.Discard()

	if cfg.CoreBin != "" {
		timeout := cfg.CheckTimeout
		if timeout <= 0 {
			timeout = DefaultCheckTimeout
		}
		cctx, cancel := context.WithTimeout(context.Background(), timeout)
		out, err := CoreCheck(cctx, cfg.CoreBin, staged.Path)
		cancel()
		if errors.Is(err, ErrCheckTimeout) {
			return nil, apperr.Newf(apperr.MihomoCheckFailed, "mihomo -t не завершился за %s, конфиг не заменён", timeout).WithDetail(system.Tail(out))
		}
		if err != nil {
			return nil, apperr.New(apperr.MihomoCheckFailed, "mihomo -t не прошёл, конфиг не заменён").WithDetail(system.Tail(out))
		}
	}

	var op *opLog
	gen := render.SecretsGeneration(cfgYAML)
	switch {
	case cfg.Ticket != nil:
		op = cfg.Ticket.op
		err = op.prepare(prev, hadPrev, wasRunning, gen, rs)
	case cfg.OpsDir != "":
		op, err = begin(cfg.OpsDir, cfg.now, prev, hadPrev, wasRunning, gen, rs)
	case cfg.Rules != nil:
		return nil, apperr.New(apperr.Internal, "запись правил вместе с конфигом требует журнала операций (OpsDir)")
	}
	if err != nil {
		return nil, apperr.Wrap(apperr.Permission, "не удалось записать журнал операции, ничего не изменено", err).WithOperation(res.OperationID)
	}
	if op != nil {
		res.OperationID = op.j.ID
		// Ответ, задуманный до мутации, на диске: его отдаст статус, если операцию закроет reconcile после обрыва.
		if err := op.setResult(res, PhasePrepared, ""); err != nil {
			return nil, apperr.Wrap(apperr.Permission, "не удалось записать журнал операции, ничего не изменено", err).WithOperation(res.OperationID)
		}
	}
	phase := func(p Phase, problem string) error {
		if op == nil {
			return nil
		}
		if err := op.set(p, problem); err != nil {
			return apperr.Wrap(apperr.RecoveryRequired, "журнал операции не записывается", err).WithOperation(res.OperationID)
		}
		return nil
	}

	if err := staged.Commit(); err != nil {
		if !fsutil.Replaced(err) {
			e := apperr.Wrap(apperr.Permission, "не удалось заменить конфиг", err).WithOperation(res.OperationID)
			_ = op.fail(PhaseRolledBack, e, "конфиг не заменён")
			return nil, e
		}
		res.Warnings = append(res.Warnings, err.Error())
	}
	if err := phase(PhaseReplaced, ""); err != nil {
		return nil, cfg.rollback(op, prev, hadPrev, wasRunning, err)
	}
	// Второй файл транзакции — до restart: при обрыве в любой точке дальше снимок в журнале вернёт оба.
	if cfg.Rules != nil {
		if err := durable(fsutil.WriteFileAtomic(cfg.Rules.Path, cfg.Rules.Data, mode, cfg.Group)); err != nil {
			return nil, cfg.rollback(op, prev, hadPrev, wasRunning,
				apperr.Wrap(apperr.Permission, "файл правил не записан", err).WithOperation(res.OperationID))
		}
	}

	var restartPhaseErr error
	ready, err := reloadAndWait(cfg, cfgYAML, func() { restartPhaseErr = phase(PhaseRestarted, "") })
	if restartPhaseErr != nil {
		return nil, cfg.rollback(op, prev, hadPrev, wasRunning, restartPhaseErr)
	}
	if err != nil {
		return nil, cfg.rollback(op, prev, hadPrev, wasRunning, err)
	}
	res.RuntimeState = string(ready.State)
	if ready.State == readiness.Degraded {
		res.Warnings = append(res.Warnings, ready.Problem)
	}

	if cfg.HistoryDir != "" {
		if id, err := recordHistory(cfg.HistoryDir, f, cfg.now()); err != nil {
			res.Warnings = append(res.Warnings, "история не записана: "+err.Error())
		} else {
			res.HistoryID = id
		}
	}
	if op != nil {
		if err := op.setResult(res, PhaseCommitted, ""); err != nil {
			e := apperr.New(apperr.RecoveryRequired, "новый конфиг применён, но итог операции не подтверждён на диске")
			return nil, e.WithDetail(err.Error()).WithOperation(res.OperationID)
		}
	}
	if op != nil {
		ops, _ := openOps(cfg.OpsDir, cfg.now)
		for _, stuck := range unfinished(ops, op.j.ID) {
			_ = stuck.set(PhaseSuperseded, "после неудачного восстановления применён и подтверждён новый конфиг ("+op.j.ID+")")
		}
		pruneOps(ops)
	}
	return res, nil
}

// stuck — есть незакрытая операция (recovery_required): загруженный mihomo может работать не с тем
// конфигом, что на диске, а готовность этого не различит. Тогда no-op нельзя — только перезапуск.
func (cfg Config) stuck() bool {
	if cfg.OpsDir == "" {
		return false
	}
	ops, err := openOps(cfg.OpsDir, cfg.now)
	return err != nil || len(unfinished(ops, cfg.Ticket.ID())) > 0
}

// probe — одна проверка runtime по конфигу; «запускается» дожидается вердикта.
func (cfg Config) probe(conf []byte) readiness.Report {
	if cfg.Check == nil {
		return cfg.readyFor(conf)
	}
	rt, err := render.RuntimeOf(conf)
	if err != nil {
		return readiness.Report{State: readiness.Unknown, Problem: err.Error()}
	}
	ctx, cancel := context.WithTimeout(context.Background(), cfg.readyTimeout())
	defer cancel()
	r := cfg.Check(ctx, rt.Spec())
	if r.State == readiness.Starting {
		return cfg.readyFor(conf)
	}
	return r
}

// unchanged — no-op: конфиг тот же, runtime готов. Ни журнала, ни перезапуска, ни новой записи истории.
func (cfg Config) unchanged(res *Result, f *rules.File, r readiness.Report) *Result {
	no := false
	res.ConfigChanged, res.RuntimeRepaired = &no, &no
	res.RuntimeState = string(r.State)
	if r.State == readiness.Degraded {
		res.Warnings = append(res.Warnings, r.Problem)
	}
	if cfg.HistoryDir != "" {
		if id, err := recordHistory(cfg.HistoryDir, f, cfg.now()); err != nil {
			res.Warnings = append(res.Warnings, "история не записана: "+err.Error())
		} else {
			res.HistoryID = id
		}
	}
	return res
}

// recordHistory не дублирует запись, если последний применённый набор уже тот же.
func recordHistory(dir string, f *rules.File, now time.Time) (string, error) {
	rev, err := rules.Revision(f)
	if err != nil {
		return "", err
	}
	if list, _ := ListHistory(dir); len(list) > 0 && list[0].Revision == rev {
		return list[0].ID, nil
	}
	e, err := WriteHistory(dir, f, now)
	return e.ID, err
}

// reloadAndWait перезапускает mihomo и ждёт доказанной готовности по конфигу conf. Без Ready
// состояние неизвестно (Report{}), но это не ошибка: так работает запись конфига без проверки runtime.
func reloadAndWait(cfg Config, conf []byte, restarted func()) (readiness.Report, error) {
	if cfg.Reload == nil {
		return readiness.Report{}, nil
	}
	if out, err := cfg.Reload(); err != nil {
		return readiness.Report{}, fmt.Errorf("%w: %s", err, system.Tail(out))
	}
	if restarted != nil {
		restarted()
	}
	if cfg.Ready == nil {
		return readiness.Report{}, nil
	}
	r := cfg.readyFor(conf)
	if !r.IsConfigVerified() {
		state := string(r.State)
		if state == "" {
			state = "unknown"
		}
		return r, fmt.Errorf("после reload узел не готов за %s (%s): %s", cfg.readyTimeout(), state, r.Problem)
	}
	return r, nil
}

func (cfg Config) readyTimeout() time.Duration {
	if cfg.ReadyTimeout > 0 {
		return cfg.ReadyTimeout
	}
	return DefaultReadyWait
}

// readyFor ждёт готовности runtime, который описывает конфиг conf.
func (cfg Config) readyFor(conf []byte) readiness.Report {
	rt, err := render.RuntimeOf(conf)
	if err != nil {
		return readiness.Report{State: readiness.Unknown, Problem: err.Error()}
	}
	ctx, cancel := context.WithTimeout(context.Background(), cfg.readyTimeout())
	defer cancel()
	return cfg.Ready(ctx, rt.Spec())
}

// restore возвращает состояние до операции: прежний конфиг (или его отсутствие) и прежний runtime.
// Успех — только подтверждённый: служба работала — перезапущена и готова по прежнему конфигу
// (его порт и секрет, а не новые); не работала — остановлена. Мало вернуть файл: после упавшего
// `systemctl restart` mihomo лежит.
func (cfg Config) restore(prev []byte, hadPrev, wasRunning bool) error {
	if hadPrev {
		if err := durable(fsutil.WriteFileAtomic(cfg.OutPath, prev, cfg.mode(), cfg.Group)); err != nil {
			return fmt.Errorf("прежний конфиг не возвращён: %w", err)
		}
	} else if err := os.Remove(cfg.OutPath); err != nil && !errors.Is(err, os.ErrNotExist) {
		return fmt.Errorf("новый конфиг не удалён: %w", err)
	}
	if cfg.Reload == nil {
		return nil
	}
	if wasRunning && hadPrev {
		if _, err := reloadAndWait(cfg, prev, nil); err != nil {
			return fmt.Errorf("прежний конфиг не поднялся: %w", err)
		}
		return nil
	}
	if cfg.Stop == nil {
		return errors.New("остановить службу нечем")
	}
	if out, err := cfg.Stop(); err != nil {
		return fmt.Errorf("служба не остановлена: %w: %s", err, system.Tail(out))
	}
	if cfg.Running != nil {
		running, err := cfg.Running()
		if err != nil {
			return fmt.Errorf("остановка не подтверждена: %w", err)
		}
		if running {
			return errors.New("служба всё ещё работает после остановки")
		}
	}
	if wasRunning {
		return errors.New("служба работала без конфига rulesd; вернуть это состояние нельзя, она остановлена")
	}
	return nil
}

// rollback — откат после неудачного reload: журнал закрывается rolled_back или остаётся
// recovery_required (тогда следующая мутация повторит восстановление).
func (cfg Config) rollback(op *opLog, prev []byte, hadPrev, wasRunning bool, cause error) error {
	id := ""
	if op != nil {
		id = op.j.ID
	}
	err := cfg.restore(prev, hadPrev, wasRunning)
	if err == nil {
		err = op.restoreRules(cfg.mode(), cfg.Group)
	}
	if err != nil {
		e := apperr.New(apperr.ReloadFailedDown, "reload упал, и вернуть прежнее состояние не удалось — mihomo может быть остановлен")
		_ = op.fail(PhaseRecoveryRequired, e, cause.Error()+"; откат: "+err.Error())
		return e.WithDetail(cause.Error() + "; откат: " + err.Error()).WithOperation(id)
	}
	msg := "reload упал, прежний конфиг возвращён и перезагружен"
	if !wasRunning {
		msg = "reload упал, прежнее состояние возвращено: служба остановлена, как и была"
	}
	e := apperr.New(apperr.ReloadFailedRolledBack, msg)
	_ = op.fail(PhaseRolledBack, e, cause.Error())
	return e.WithDetail(cause.Error()).WithOperation(id)
}

// ErrCheckTimeout — `mihomo -t` не уложился в срок и убит вместе с дочерними процессами.
var ErrCheckTimeout = errors.New("mihomo -t не завершился вовремя")

// checkOutputLimit — сколько вывода `mihomo -t` храним (последние байты, где обычно ошибка).
const checkOutputLimit = 64 << 10

// CoreCheck запускает `mihomo -t` в пустом временном каталоге: проверка не должна
// оставлять следов рядом с рабочим конфигом. По истечении ctx убивается вся группа процессов.
func CoreCheck(ctx context.Context, bin, cfgPath string) ([]byte, error) {
	home, err := os.MkdirTemp("", "rulesd-check-")
	if err != nil {
		return nil, err
	}
	defer os.RemoveAll(home)
	out := &tailBuffer{max: checkOutputLimit}
	cmd := exec.CommandContext(ctx, bin, "-t", "-d", home, "-f", cfgPath)
	cmd.Stdout, cmd.Stderr = out, out
	cmd.SysProcAttr = &syscall.SysProcAttr{Setpgid: true}
	cmd.Cancel = func() error { return syscall.Kill(-cmd.Process.Pid, syscall.SIGKILL) }
	cmd.WaitDelay = time.Second
	err = cmd.Run()
	if ctx.Err() != nil {
		return out.Bytes(), fmt.Errorf("%w: %v", ErrCheckTimeout, ctx.Err())
	}
	return out.Bytes(), err
}

// tailBuffer хранит не больше max последних байт.
type tailBuffer struct {
	mu  sync.Mutex
	buf []byte
	max int
}

func (b *tailBuffer) Write(p []byte) (int, error) {
	b.mu.Lock()
	defer b.mu.Unlock()
	b.buf = append(b.buf, p...)
	if over := len(b.buf) - b.max; over > 0 {
		b.buf = append(b.buf[:0], b.buf[over:]...)
	}
	return len(p), nil
}

func (b *tailBuffer) Bytes() []byte {
	b.mu.Lock()
	defer b.mu.Unlock()
	return append([]byte(nil), b.buf...)
}
