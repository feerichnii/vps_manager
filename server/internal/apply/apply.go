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
	// Успех — только Healthy или Degraded; иначе откат.
	Ready        func(ctx context.Context, n *node.Node) readiness.Report
	ReadyTimeout time.Duration // 0 — DefaultReadyWait

	Now func() time.Time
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
}

// Apply применяет узел и правила. Ошибки типизированы (*apperr.Error).
func Apply(cfg Config, n *node.Node, f *rules.File) (*Result, error) {
	mode := cfg.FileMode
	if mode == 0 {
		mode = 0o640
	}
	cfgYAML, err := render.Render(n, f, render.Options{Getenv: cfg.Getenv})
	if err != nil {
		return nil, apperr.Wrap(apperr.Validation, "конфиг не собран", err)
	}
	rev, _ := rules.Revision(f)
	nodeRev, _ := n.Revision()
	res := &Result{Revision: rev, NodeRevision: nodeRev, Warnings: []string{}}

	// Прежний конфиг — до любой мутации: без него нечем откатиться. Нет файла — первый apply;
	// любая другая ошибка (EACCES, EIO) — состояние неизвестно, runtime не трогаем.
	prev, err := readFile(cfg.OutPath)
	hadPrev := err == nil
	if err != nil && !errors.Is(err, os.ErrNotExist) {
		return nil, apperr.Wrap(apperr.Permission, "не удалось прочитать текущий конфиг mihomo, ничего не изменено", err)
	}
	res.Changed = !hadPrev || string(prev) != string(cfgYAML)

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

	if err := staged.Commit(); err != nil {
		if !fsutil.Replaced(err) {
			return nil, apperr.Wrap(apperr.Permission, "не удалось заменить конфиг", err)
		}
		res.Warnings = append(res.Warnings, err.Error())
	}

	ready, err := reloadAndWait(cfg, n)
	if err != nil {
		return nil, rollback(cfg, n, prev, hadPrev, mode, err)
	}
	res.RuntimeState = string(ready.State)
	if ready.State == readiness.Degraded {
		res.Warnings = append(res.Warnings, ready.Problem)
	}

	if cfg.HistoryDir != "" {
		now := time.Now
		if cfg.Now != nil {
			now = cfg.Now
		}
		if id, err := recordHistory(cfg.HistoryDir, f, now()); err != nil {
			res.Warnings = append(res.Warnings, "история не записана: "+err.Error())
		} else {
			res.HistoryID = id
		}
	}
	return res, nil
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

// reloadAndWait перезапускает mihomo и ждёт доказанной готовности. Без Ready состояние неизвестно
// (Report{}), но это не ошибка: так работает запись конфига без проверки runtime.
func reloadAndWait(cfg Config, n *node.Node) (readiness.Report, error) {
	if cfg.Reload == nil {
		return readiness.Report{}, nil
	}
	if out, err := cfg.Reload(); err != nil {
		return readiness.Report{}, fmt.Errorf("%w: %s", err, system.Tail(out))
	}
	if cfg.Ready == nil {
		return readiness.Report{}, nil
	}
	timeout := cfg.ReadyTimeout
	if timeout <= 0 {
		timeout = DefaultReadyWait
	}
	ctx, cancel := context.WithTimeout(context.Background(), timeout)
	defer cancel()
	r := cfg.Ready(ctx, n)
	if !r.State.Ready() {
		state := string(r.State)
		if state == "" {
			state = "unknown"
		}
		return r, fmt.Errorf("после reload узел не готов за %s (%s): %s", timeout, state, r.Problem)
	}
	return r, nil
}

// rollback возвращает прежний конфиг. Мало вернуть файл: после упавшего `systemctl restart`
// mihomo лежит, поэтому прежний конфиг надо ещё и перезагрузить.
func rollback(cfg Config, n *node.Node, prev []byte, hadPrev bool, mode os.FileMode, cause error) error {
	if !hadPrev {
		_ = os.Remove(cfg.OutPath)
		return apperr.New(apperr.ReloadFailedDown, "reload упал, нового конфига нет, прежнего не было — mihomo может быть остановлен").WithDetail(cause.Error())
	}
	if err := fsutil.WriteFileAtomic(cfg.OutPath, prev, mode, cfg.Group); err != nil && !fsutil.Replaced(err) {
		return apperr.New(apperr.ReloadFailedDown, "reload упал, и вернуть прежний конфиг не удалось — mihomo может быть остановлен").WithDetail(cause.Error() + "; " + err.Error())
	}
	if _, err := reloadAndWait(cfg, n); err != nil {
		return apperr.New(apperr.ReloadFailedDown, "reload упал; прежний конфиг возвращён, но его reload тоже упал — mihomo может быть остановлен").WithDetail(cause.Error() + "; " + err.Error())
	}
	return apperr.New(apperr.ReloadFailedRolledBack, "reload упал, прежний конфиг возвращён и перезагружен").WithDetail(cause.Error())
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
