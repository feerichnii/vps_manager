package apply

import (
	"crypto/rand"
	"encoding/hex"
	"encoding/json"
	"errors"
	"fmt"
	"os"
	"path/filepath"
	"regexp"
	"sort"
	"time"

	"github.com/feerichnii/vps_manager/server/internal/apperr"
	"github.com/feerichnii/vps_manager/server/internal/fsutil"
)

// Журнал операции apply: снимок до мутации и фазы на диске, чтобы после обрыва (kill, reboot)
// следующая мутация под блокировкой знала, что откатывать. Каталог операции root-only (0700),
// файлы 0600: в снимке прежний конфиг mihomo вместе с секретом controller. После закрытия
// операции снимок удаляется, журнал остаётся (последние keepFinished).

// Phase — шаг операции.
type Phase string

const (
	PhaseAccepted         Phase = "accepted"          // запрос клиента принят под блокировкой, ничего не изменено
	PhaseRejected         Phase = "rejected"          // отказ до замены конфига, ничего не изменено
	PhasePrepared         Phase = "prepared"          // снимок записан, рабочий конфиг ещё прежний
	PhaseReplaced         Phase = "replaced"          // новый конфиг на месте, restart не подтверждён
	PhaseRestarted        Phase = "restarted"         // restart прошёл, готовность не подтверждена
	PhaseCommitted        Phase = "committed"         // новый конфиг работает
	PhaseRolledBack       Phase = "rolled_back"       // прежнее состояние возвращено и подтверждено
	PhaseRecoveryRequired Phase = "recovery_required" // откат не удался; следующая мутация повторит его
	PhaseSuperseded       Phase = "superseded"        // после recovery_required успешно применён новый конфиг
)

// Finished — операция закрыта, восстанавливать нечего.
func (p Phase) Finished() bool {
	return p == PhaseCommitted || p == PhaseRolledBack || p == PhaseSuperseded || p == PhaseRejected
}

// Journal — состояние операции на диске. Секретов в нём нет.
type Journal struct {
	ID    string `json:"id"`
	Kind  string `json:"kind"`
	Phase Phase  `json:"phase"`
	// Params — параметры запроса клиента без секретов: повтор ID сверяется по Kind и Params.
	Params string `json:"params,omitempty"`
	// Result — ответ операции (после commit); Error — её ошибка без detail (в detail бывает вывод
	// mihomo -t). По ним повтор ID и запрос статуса отдают итог, не выполняя операцию снова.
	Result      json.RawMessage `json:"result,omitempty"`
	Error       *apperr.Error   `json:"error,omitempty"`
	HadPrevious bool            `json:"had_previous"` // прежний конфиг был; иначе откат — его отсутствие
	WasRunning  bool            `json:"was_running"`  // служба работала до операции; иначе откат — остановка
	// SecretsGeneration — поколение секретов env, которое применяет операция (счётчик, не хеш).
	SecretsGeneration string    `json:"secrets_generation,omitempty"`
	Problem           string    `json:"problem,omitempty"`
	StartedAt         time.Time `json:"started_at"`
	UpdatedAt         time.Time `json:"updated_at"`
}

const (
	journalName  = "journal.json"
	snapshotName = "previous.yaml"
	keepFinished = 20
)

var operationIDRe = regexp.MustCompile(`^op-\d{8}T\d{6}\.\d{3}Z-[0-9a-f]{12}$`)

func newOperationID(now time.Time) string {
	b := make([]byte, 6)
	_, _ = rand.Read(b)
	return "op-" + now.UTC().Format("20060102T150405.000Z") + "-" + hex.EncodeToString(b)
}

type opLog struct {
	dir string
	j   Journal
	now func() time.Time
}

// begin записывает снимок и журнал в фазе prepared. Ошибка — ничего не изменено.
func begin(opsDir string, now func() time.Time, prev []byte, hadPrev, wasRunning bool, gen string) (*opLog, error) {
	if err := os.MkdirAll(opsDir, 0o700); err != nil {
		return nil, err
	}
	if err := os.Chmod(opsDir, 0o700); err != nil {
		return nil, err
	}
	t := now().UTC()
	o := &opLog{now: now, j: Journal{ID: newOperationID(t), Kind: "apply", StartedAt: t}}
	o.dir = filepath.Join(opsDir, o.j.ID)
	if err := os.Mkdir(o.dir, 0o700); err != nil {
		return nil, err
	}
	// Снимок раньше журнала: каталог без журнала (обрыв здесь) — ничего не изменено, его просто убирают.
	if err := o.prepare(prev, hadPrev, wasRunning, gen); err != nil {
		_ = os.RemoveAll(o.dir)
		return nil, err
	}
	return o, nil
}

// prepare записывает снимок, затем журнал в фазе prepared. Ошибка — фаза прежняя, ничего не изменено.
func (o *opLog) prepare(prev []byte, hadPrev, wasRunning bool, gen string) error {
	if hadPrev {
		if err := durable(fsutil.WriteFileAtomic(filepath.Join(o.dir, snapshotName), prev, 0o600, "")); err != nil {
			return err
		}
	}
	j := o.j
	o.j.Phase, o.j.HadPrevious, o.j.WasRunning, o.j.SecretsGeneration = PhasePrepared, hadPrev, wasRunning, gen
	o.j.UpdatedAt = o.now().UTC()
	err := o.save()
	if err == nil {
		err = fsutil.SyncDir(filepath.Dir(o.dir))
	}
	if err != nil {
		o.j = j
		_ = os.Remove(filepath.Join(o.dir, snapshotName))
		if j.Phase == PhaseAccepted {
			_ = o.save()
		}
	}
	return err
}

// durable: для журнала и снимка fsync каталога обязателен. Ошибка означает, что итог на диске
// неопределён, поэтому операцию нельзя считать успешно записанной.
func durable(err error) error {
	return err
}

func (o *opLog) save() error {
	data, err := json.MarshalIndent(o.j, "", "  ")
	if err != nil {
		return err
	}
	return durable(fsutil.WriteFileAtomic(filepath.Join(o.dir, journalName), append(data, '\n'), 0o600, ""))
}

// fail переводит операцию в фазу с ошибкой: её отдадут повтор ID и запрос статуса.
func (o *opLog) fail(p Phase, e *apperr.Error, problem string) error {
	if o == nil {
		return nil
	}
	o.j.Result, o.j.Error = nil, safeError(e, o.j.ID)
	return o.set(p, problem)
}

// safeError — код и сообщение без detail: в detail бывает вывод mihomo -t и systemctl.
func safeError(e *apperr.Error, id string) *apperr.Error {
	return &apperr.Error{Code: e.Code, Message: e.Message, OperationID: id}
}

// set переводит операцию в фазу. Закрытая операция теряет снимок: он больше не нужен, а в нём секрет.
func (o *opLog) set(p Phase, problem string) error {
	if o == nil {
		return nil
	}
	o.j.Phase, o.j.Problem, o.j.UpdatedAt = p, problem, o.now().UTC()
	if err := o.save(); err != nil {
		return fmt.Errorf("журнал операции %s (%s) не записан: %w", o.j.ID, p, err)
	}
	if p.Finished() {
		_ = os.Remove(filepath.Join(o.dir, snapshotName))
	}
	return nil
}

func (o *opLog) snapshot() ([]byte, error) {
	if !o.j.HadPrevious {
		return nil, nil
	}
	return os.ReadFile(filepath.Join(o.dir, snapshotName))
}

// openOps читает журналы операций, старые первыми. Каталог без журнала — обрыв в begin
// до любой мутации: он удаляется.
func openOps(opsDir string, now func() time.Time) ([]*opLog, error) {
	entries, err := os.ReadDir(opsDir)
	if errors.Is(err, os.ErrNotExist) {
		return nil, nil
	}
	if err != nil {
		return nil, err
	}
	var ops []*opLog
	for _, e := range entries {
		if !e.IsDir() || !operationIDRe.MatchString(e.Name()) {
			continue
		}
		dir := filepath.Join(opsDir, e.Name())
		data, err := os.ReadFile(filepath.Join(dir, journalName))
		if errors.Is(err, os.ErrNotExist) {
			_ = os.RemoveAll(dir)
			continue
		}
		if err != nil {
			return nil, err
		}
		o := &opLog{dir: dir, now: now}
		if err := json.Unmarshal(data, &o.j); err != nil || o.j.ID != e.Name() {
			return nil, fmt.Errorf("журнал %s повреждён", e.Name())
		}
		ops = append(ops, o)
	}
	// По времени сервера: ID клиента начинается с его часов, а они могут спешить или отставать.
	sort.Slice(ops, func(i, k int) bool {
		a, b := ops[i].j, ops[k].j
		if !a.StartedAt.Equal(b.StartedAt) {
			return a.StartedAt.Before(b.StartedAt)
		}
		return a.ID < b.ID
	})
	return ops, nil
}

func unfinished(ops []*opLog, except string) []*opLog {
	var out []*opLog
	for _, o := range ops {
		if !o.j.Phase.Finished() && o.j.ID != except {
			out = append(out, o)
		}
	}
	return out
}

// pruneOps оставляет keepFinished последних закрытых операций; незакрытые не трогает.
func pruneOps(ops []*opLog) {
	var done []*opLog
	for _, o := range ops {
		if o.j.Phase.Finished() {
			done = append(done, o)
		}
	}
	for i := 0; i < len(done)-keepFinished; i++ {
		_ = os.RemoveAll(done[i].dir)
	}
}

// ReadOperation возвращает журнал операции по ID.
func ReadOperation(opsDir, id string) (*Journal, error) {
	if !operationIDRe.MatchString(id) {
		return nil, fmt.Errorf("некорректный ID операции %q", id)
	}
	data, err := os.ReadFile(filepath.Join(opsDir, id, journalName))
	if err != nil {
		return nil, err
	}
	var j Journal
	if err := json.Unmarshal(data, &j); err != nil {
		return nil, fmt.Errorf("журнал %s повреждён", id)
	}
	return &j, nil
}

// Reconcile под блокировкой rulesd доводит незакрытые операции до конца. Restart прошёл и узел
// готов с конфигом на диске — операция зафиксирована; иначе возвращается снимок и прежний runtime.
// Если вернуть не удалось — RecoveryRequired, журнал остаётся recovery_required, и следующая
// мутация повторит попытку. config строится только при наличии незакрытых операций.
func Reconcile(opsDir string, config func() (Config, error)) error {
	ops, err := openOps(opsDir, time.Now)
	if err != nil {
		return apperr.Wrap(apperr.RecoveryRequired, "журнал операций rulesd не читается", err)
	}
	// accepted под блокировкой — владелец умер до замены конфига (блокировку он держит до итога).
	var open []*opLog
	for _, o := range unfinished(ops, "") {
		if o.j.Phase != PhaseAccepted {
			open = append(open, o)
			continue
		}
		if err := o.fail(PhaseRejected, interrupted("прервана до замены конфига mihomo, runtime не менялся"), ""); err != nil {
			return apperr.Wrap(apperr.RecoveryRequired, "журнал операций rulesd не записывается", err).WithOperation(o.j.ID)
		}
	}
	if len(open) == 0 {
		pruneOps(ops)
		return nil
	}
	cfg, err := config()
	if err != nil {
		return apperr.Wrap(apperr.RecoveryRequired, "незавершённую операцию нечем восстановить", err).WithOperation(open[0].j.ID)
	}
	for _, o := range open {
		o.now = cfg.now
		if err := cfg.reconcile(o); err != nil {
			return err
		}
	}
	pruneOps(ops)
	return nil
}

func interrupted(msg string) *apperr.Error { return apperr.New(apperr.Interrupted, msg) }

func (cfg Config) reconcile(o *opLog) error {
	fail := func(msg string, err error) error {
		problem := msg + ": " + err.Error()
		e := apperr.New(apperr.RecoveryRequired, "незавершённая операция не восстановлена")
		_ = o.fail(PhaseRecoveryRequired, e, problem)
		return e.WithDetail(problem).WithOperation(o.j.ID)
	}
	cur, err := readFile(cfg.OutPath)
	curExists := err == nil
	if err != nil && !errors.Is(err, os.ErrNotExist) {
		return fail("текущий конфиг не читается", err)
	}
	prev, err := o.snapshot()
	if err != nil {
		return fail("снимок прежнего конфига не читается", err)
	}

	switch o.j.Phase {
	case PhasePrepared:
		if curExists == o.j.HadPrevious && string(cur) == string(prev) {
			return o.fail(PhaseRolledBack, interrupted("прервана до замены конфига, ничего не изменено"), "")
		}
	case PhaseRestarted:
		if curExists && cfg.Ready != nil {
			if r := cfg.readyFor(cur); r.IsConfigVerified() {
				// Result — ответ, задуманный до мутации (Apply пишет его в журнал заранее).
				return o.set(PhaseCommitted, "прервана после restart; узел готов с новым конфигом")
			}
		}
	}
	if err := cfg.restore(prev, o.j.HadPrevious, o.j.WasRunning); err != nil {
		return fail("откат после обрыва не удался", err)
	}
	return o.fail(PhaseRolledBack, interrupted("прервана; прежнее состояние возвращено"), "")
}
