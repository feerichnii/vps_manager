package cli

import (
	"bytes"
	"encoding/json"
	"os"
	"path/filepath"
	"strings"
	"testing"

	"github.com/feerichnii/vps_manager/server/internal/apperr"
	"github.com/feerichnii/vps_manager/server/internal/apply"
	"github.com/feerichnii/vps_manager/server/internal/paths"
)

// status — контракт для VPS Manager: ingress с остановленным mihomo (без контроллера, без связей).
func TestStatusGolden(t *testing.T) {
	e := installRole(t, "ingress")
	if err := os.Remove(filepath.Join(e.state, "active."+paths.MihomoUnit)); err != nil {
		t.Fatal(err)
	}
	code, out := run(t, e.root, "status")
	if code != 0 {
		t.Fatal(out)
	}
	golden(t, "status", out)
	for _, field := range []string{"operation_id", "runtime_state", "recovery_required"} {
		if strings.Contains(out, field) {
			t.Errorf("пустое аддитивное поле %s не должно выводиться: %s", field, out)
		}
	}
}

func encode(t *testing.T, v any) string {
	t.Helper()
	var b bytes.Buffer
	if err := writeJSON(&b, v); err != nil {
		t.Fatal(err)
	}
	return b.String()
}

// Новые поля аддитивны: без значений ответы apply/rollback/status совпадают со старыми golden-файлами,
// а с ними — с *_operation.golden.json, которые разбирает клиент.
func TestOperationFieldsAreAdditive(t *testing.T) {
	base := apply.Result{
		Revision: "sha256:<hex>", NodeRevision: "sha256:<hex>", Changed: true,
		HistoryID: "<history-id>", Warnings: []string{},
	}
	if got := encode(t, base); !strings.Contains(got, `"warnings": []`) || strings.Contains(got, "operation") {
		t.Fatalf("старый формат изменился: %s", got)
	}
	golden(t, "apply", encode(t, base))

	withOp := base
	withOp.Operation = apply.Operation{
		OperationID: "op-20261228T120000Z-0001", RuntimeState: "degraded", RecoveryRequired: true,
	}
	golden(t, "apply_operation", encode(t, withOp))
	golden(t, "rollback_operation", encode(t, rollbackResult{Result: &withOp, RestoredID: "<history-id>"}))

	st := statusResult{
		Role:  "ingress",
		Links: []linkStatus{}, Groups: []groupStatus{}, Authorized: []string{},
		Operation: apply.Operation{OperationID: "op-20261228T120000Z-0001", RuntimeState: "healthy"},
	}
	st.Mihomo.Active = true
	st.Mihomo.Controller = true
	golden(t, "status_operation", encode(t, st))
}

func TestNewErrorCodesKeepTheEnvelope(t *testing.T) {
	for code, name := range map[string]string{
		apperr.Busy: "error_busy", apperr.Timeout: "error_timeout", apperr.RecoveryRequired: "error_recovery_required",
	} {
		out := encode(t, errorBody{apperr.New(code, "сообщение").WithDetail("подробности")})
		golden(t, name, out)
		var v struct {
			Error struct{ Code, Message, Detail string }
		}
		if err := json.Unmarshal([]byte(out), &v); err != nil || v.Error.Code != code {
			t.Errorf("%s: %v %s", code, err, out)
		}
	}
	// Старые коды не меняются: клиент сравнивает строки.
	old := map[string]string{
		apperr.NotInstalled: "not_installed", apperr.APIMismatch: "api_mismatch", apperr.Validation: "validation",
		apperr.RevisionConflict: "revision_conflict", apperr.MihomoCheckFailed: "mihomo_check_failed",
		apperr.ReloadFailedRolledBack: "reload_failed_rolled_back", apperr.ReloadFailedDown: "reload_failed_down",
		apperr.LinkUnreachable: "link_unreachable", apperr.Permission: "permission", apperr.Internal: "internal",
	}
	for got, want := range old {
		if got != want {
			t.Errorf("код %q изменился на %q", want, got)
		}
	}
}
