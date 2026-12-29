package apply

import (
	"encoding/json"
	"errors"
	"fmt"
	"os"
	"path/filepath"
	"time"

	"github.com/feerichnii/vps_manager/server/internal/apperr"
	"github.com/feerichnii/vps_manager/server/internal/fsutil"
)

// Request — мутация с ID от клиента. Клиент, не дождавшийся ответа, спрашивает статус по ID, а не
// повторяет мутацию; повтор того же ID не выполняет её снова, а отдаёт сохранённый итог.
type Request struct {
	ID     string
	Kind   string // apply | rollback
	Params string // параметры без секретов в каноническом виде: "restart=false", "history=<id>"
}

// ValidOperationID — формат ID операции: op-<UTC время>-<12 hex>; клиент генерирует его так же.
func ValidOperationID(id string) bool { return operationIDRe.MatchString(id) }

// Ticket — запись операции клиента, созданная под блокировкой до любых изменений.
type Ticket struct{ op *opLog }

// ID операции; у nil — пусто.
func (t *Ticket) ID() string {
	if t == nil {
		return ""
	}
	return t.op.j.ID
}

// Accept под блокировкой rulesd. Новый ID — Ticket в фазе accepted; известный ID с тем же видом и
// параметрами — его журнал (для Replay), без Ticket; с другими — OperationConflict.
func Accept(opsDir string, now func() time.Time, req Request) (*Ticket, *Journal, error) {
	if !ValidOperationID(req.ID) {
		return nil, nil, apperr.Newf(apperr.Validation, "некорректный ID операции %q", req.ID)
	}
	prior, err := ReadOperation(opsDir, req.ID)
	switch {
	case err == nil:
		if prior.Kind != req.Kind || prior.Params != req.Params {
			return nil, nil, apperr.Newf(apperr.OperationConflict,
				"ID %s уже занят операцией %s (%s); повтор с другими параметрами отклонён", req.ID, prior.Kind, prior.Params).WithOperation(req.ID)
		}
		return nil, prior, nil
	case !errors.Is(err, os.ErrNotExist):
		return nil, nil, apperr.Wrap(apperr.Permission, "журнал операции не читается, ничего не изменено", err)
	}

	if err := os.MkdirAll(opsDir, 0o700); err != nil {
		return nil, nil, apperr.Wrap(apperr.Permission, "не удалось создать каталог журналов, ничего не изменено", err)
	}
	if err := os.Chmod(opsDir, 0o700); err != nil {
		return nil, nil, apperr.Wrap(apperr.Permission, "не удалось закрыть каталог журналов, ничего не изменено", err)
	}
	t := now().UTC()
	o := &opLog{dir: filepath.Join(opsDir, req.ID), now: now, j: Journal{
		ID: req.ID, Kind: req.Kind, Params: req.Params, Phase: PhaseAccepted, StartedAt: t, UpdatedAt: t,
	}}
	// Каталог без журнала остаётся после обрыва в Accept: в нём ничего нет.
	_ = os.RemoveAll(o.dir)
	err = os.Mkdir(o.dir, 0o700)
	if err == nil {
		err = o.save()
	}
	if err == nil {
		err = fsutil.SyncDir(opsDir)
	}
	if err != nil {
		_ = os.RemoveAll(o.dir)
		return nil, nil, apperr.Wrap(apperr.Permission, "не удалось записать журнал операции, ничего не изменено", err)
	}
	return &Ticket{op: o}, nil, nil
}

// Finish записывает итог операции клиента: ответ или ошибку. Операция, не дошедшая до замены
// конфига, закрывается: успех — committed (no-op), ошибка — rejected. Фазу, которую уже выставил
// Apply (rolled_back, recovery_required…), итог не меняет.
func (t *Ticket) Finish(res any, err error) error {
	if t == nil {
		return nil
	}
	o := t.op
	p := o.j.Phase
	if err != nil {
		e := apperr.From(err)
		switch p {
		case PhaseAccepted:
			p = PhaseRejected
		case PhaseCommitted:
			// Apply подтвердил конфиг, а обёртка упала: runtime новый, итог клиенту — ошибка.
			// Такая операция не закрыта: её разберёт следующая мутация или ручное восстановление.
			p = PhaseRecoveryRequired
		}
		return o.fail(p, e, o.j.Problem)
	}
	if p == PhaseAccepted {
		p = PhaseCommitted
	}
	if serr := o.setResult(res, p, o.j.Problem); serr != nil {
		return serr
	}
	if ops, oerr := openOps(filepath.Dir(o.dir), o.now); oerr == nil {
		pruneOps(ops)
	}
	return nil
}

// Replay — итог уже выполненной операции для повтора её ID.
func Replay(j *Journal) (any, error) {
	switch {
	case j.Error != nil:
		e := *j.Error
		e.OperationID = j.ID
		return nil, &e
	case j.Phase == PhaseCommitted && len(j.Result) > 0:
		return j.Result, nil
	}
	return nil, apperr.Newf(apperr.Internal, "операция %s в фазе %s, итог не сохранён", j.ID, j.Phase).WithOperation(j.ID)
}

// OperationStatus — ответ на запрос статуса операции. Result есть только у committed.
type OperationStatus struct {
	ID        string          `json:"id"`
	Kind      string          `json:"kind"`
	Phase     Phase           `json:"phase"`
	Finished  bool            `json:"finished"`
	Problem   string          `json:"problem,omitempty"`
	Error     *apperr.Error   `json:"error,omitempty"`
	Result    json.RawMessage `json:"result,omitempty"`
	StartedAt time.Time       `json:"started_at"`
	UpdatedAt time.Time       `json:"updated_at"`
}

// Status читает журнал операции без блокировки: записи атомарны.
func Status(opsDir, id string) (*OperationStatus, error) {
	if !ValidOperationID(id) {
		return nil, apperr.Newf(apperr.Validation, "некорректный ID операции %q", id)
	}
	j, err := ReadOperation(opsDir, id)
	if errors.Is(err, os.ErrNotExist) {
		return nil, apperr.Newf(apperr.OperationNotFound, "операция %s на сервере не найдена: не начиналась или давно удалена", id).WithOperation(id)
	}
	if err != nil {
		return nil, apperr.Wrap(apperr.Internal, fmt.Sprintf("журнал операции %s не читается", id), err).WithOperation(id)
	}
	s := &OperationStatus{
		ID: j.ID, Kind: j.Kind, Phase: j.Phase, Finished: j.Phase.Finished(), Problem: j.Problem,
		Error: j.Error, StartedAt: j.StartedAt, UpdatedAt: j.UpdatedAt,
	}
	if j.Phase == PhaseCommitted {
		s.Result = j.Result
	}
	return s, nil
}
