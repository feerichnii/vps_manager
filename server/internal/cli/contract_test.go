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
	"github.com/feerichnii/vps_manager/server/internal/readiness/readinesstest"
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
	for _, field := range []string{"operation_id", "recovery_required"} {
		if strings.Contains(out, field) {
			t.Errorf("пустое аддитивное поле %s не должно выводиться: %s", field, out)
		}
	}
	if !strings.Contains(out, `"runtime_state": "down"`) {
		t.Errorf("mihomo остановлен — runtime_state должен быть down: %s", out)
	}
}

func TestStatusRuntimeStateNeedsEvidence(t *testing.T) {
	e := newApplyEnv(t)
	p := paths.Paths{Root: e.root}
	state := func() string {
		t.Helper()
		_, out := run(t, e.root, "status")
		var st struct {
			RuntimeState *string `json:"runtime_state"`
		}
		if err := json.Unmarshal([]byte(out), &st); err != nil {
			t.Fatal(out)
		}
		if st.RuntimeState == nil {
			return "<absent>"
		}
		return *st.RuntimeState
	}

	if got := state(); got != "healthy" {
		t.Fatalf("работающий mihomo: %s", got)
	}
	e.runtime.WriteProc(t, 9999)
	if got := state(); got != "down" {
		t.Fatalf("чужой listener: %s", got)
	}
	e.runtime.WriteProc(t, readinesstest.MainPID)
	writeFile(t, p.Env(), "# без секрета\n", 0o640)
	if got := state(); got != "<absent>" {
		t.Fatalf("без секрета контроллера готовность не доказать, а получено %s", got)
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

// Новые поля аддитивны: без значений ответы apply/rollback/status совпадают с форматом старого
// сервера (*_legacy.golden.json), а с ними — с *_operation.golden.json, которые разбирает клиент.
func TestOperationFieldsAreAdditive(t *testing.T) {
	base := apply.Result{
		Revision: "sha256:<hex>", NodeRevision: "sha256:<hex>", Changed: true,
		HistoryID: "<history-id>", Warnings: []string{},
	}
	if got := encode(t, base); !strings.Contains(got, `"warnings": []`) || strings.Contains(got, "operation") || strings.Contains(got, "runtime_state") {
		t.Fatalf("старый формат изменился: %s", got)
	}
	golden(t, "apply_legacy", encode(t, base))
	golden(t, "rollback_legacy", encode(t, rollbackResult{Result: &base, RestoredID: "<history-id>"}))
	legacy := statusResult{Role: "ingress", Links: []linkStatus{}, Groups: []groupStatus{}, Authorized: []string{}}
	golden(t, "status_legacy", encode(t, legacy))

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
