package cli

import (
	"context"
	"errors"
	"path/filepath"
	"time"

	"github.com/feerichnii/vps_manager/server/internal/apperr"
	"github.com/feerichnii/vps_manager/server/internal/apply"
	"github.com/feerichnii/vps_manager/server/internal/fsutil"
)

// featureOperationID — сервер принимает --operation-id и отвечает на `operation ID` (version.features).
const featureOperationID = "operation_id"

// runRequest выполняет мутацию под уже взятой блокировкой. С ID клиента операция сначала
// записывается (accepted), итог сохраняется в её журнал, а повтор того же ID возвращает этот итог,
// не выполняя мутацию снова. Без ID — как раньше.
func (c *Context) runRequest(req apply.Request, run func(*apply.Ticket) (any, error)) (any, error) {
	if req.ID == "" {
		return run(nil)
	}
	t, prior, err := apply.Accept(c.Paths.Operations(), time.Now, req)
	if err != nil {
		return nil, err
	}
	if prior != nil {
		return apply.Replay(prior)
	}
	res, err := run(t)
	if err != nil {
		if e := apperr.From(err); e.OperationID == "" {
			err = e.WithOperation(req.ID)
		}
	}
	if ferr := t.Finish(res, err); ferr != nil {
		detail := ferr.Error()
		if err != nil {
			detail = apperr.From(err).Error() + "; " + detail
		}
		return nil, apperr.New(apperr.RecoveryRequired, "итог операции не записан в журнал").WithDetail(detail).WithOperation(req.ID)
	}
	return res, err
}

func validOperationFlag(id string) error {
	if id != "" && !apply.ValidOperationID(id) {
		return apperr.Newf(apperr.Validation, "некорректный --operation-id %q: нужен op-YYYYMMDDTHHMMSS.mmmZ-<12 hex>", id)
	}
	return nil
}

type operationResult struct {
	Operation *apply.OperationStatus `json:"operation"`
	// Running — блокировку узла кто-то держит: незакрытая операция, вероятно, ещё идёт. Незакрытая
	// без блокировки прервана (kill, reboot) и будет закрыта следующей мутацией.
	Running bool `json:"running"`
}

// cmdOperation — статус операции по ID: фаза, ошибка без detail, время, ответ (если committed).
// Только чтение, без блокировки: клиент спрашивает его, пока операция ещё идёт.
func cmdOperation(ctx *Context, args []string) (any, error) {
	if len(args) != 1 {
		return nil, usageError{"operation ID"}
	}
	s, err := apply.Status(ctx.Paths.Operations(), args[0])
	if err != nil {
		return nil, err
	}
	res := operationResult{Operation: s}
	if !s.Finished {
		res.Running = ctx.lockHeld()
	}
	return res, nil
}

// lockHeld — блокировку узла держит другой процесс (одна попытка, без ожидания).
func (c *Context) lockHeld() bool {
	cctx, cancel := context.WithCancel(context.Background())
	cancel()
	unlock, err := fsutil.Lock(cctx, filepath.Join(c.Paths.Etc(), ".lock"))
	if err == nil {
		unlock()
		return false
	}
	return errors.Is(err, fsutil.ErrLocked)
}
