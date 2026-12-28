package cli

import (
	"strings"

	"github.com/feerichnii/vps_manager/server/internal/apperr"
	"github.com/feerichnii/vps_manager/server/internal/node"
	"github.com/feerichnii/vps_manager/server/internal/rules"
)

type linkOrderResult struct {
	Group        string   `json:"group"`
	Members      []string `json:"members"`
	Changed      bool     `json:"changed"`
	NodeRevision string   `json:"node_revision"`
}

// reorderMembers ставит wanted в начало в заданном порядке; остальные участники идут следом, как стояли.
func reorderMembers(current, wanted []string) ([]string, error) {
	out := make([]string, 0, len(current))
	for _, name := range wanted {
		if name == "" {
			return nil, apperr.New(apperr.Validation, "в --members пустое имя")
		}
		if !containsStr(current, name) {
			return nil, apperr.Newf(apperr.Validation, "в группе нет участника %q", name)
		}
		if containsStr(out, name) {
			return nil, apperr.Newf(apperr.Validation, "участник %q указан дважды", name)
		}
		out = append(out, name)
	}
	for _, name := range current {
		if !containsStr(out, name) {
			out = append(out, name)
		}
	}
	return out, nil
}

// cmdLinkOrder задаёт порядок группы fallback: трафик несёт первый живой участник.
// link add только дописывает новые выходы в конец, поэтому порядок меняется отдельной командой.
// В mihomo новый порядок попадает после apply.
func cmdLinkOrder(ctx *Context, args []string) (any, error) {
	fs := newFlags("link order")
	group := fs.String("group", "", "группа fallback")
	list := fs.String("members", "", "участники по порядку через запятую: первый — основной")
	if err := fs.Parse(args); err != nil || fs.NArg() != 0 || *group == "" || *list == "" {
		return nil, usageError{"link order --group G --members A,B,..."}
	}
	if _, err := requireRole(ctx, rules.RoleIngress, "link order"); err != nil {
		return nil, err
	}
	unlock, err := ctx.lock()
	if err != nil {
		return nil, err
	}
	defer unlock()

	// читаем под блокировкой: иначе можно затереть одновременную правку node.yaml
	n, err := loadNode(ctx)
	if err != nil {
		return nil, err
	}
	g := n.Find(*group)
	switch {
	case g == nil:
		return nil, apperr.Newf(apperr.Validation, "группы %q нет в node.yaml", *group)
	case g.Type != node.TypeFallback:
		return nil, apperr.Newf(apperr.Validation, "%q — не группа fallback", *group)
	}
	members, err := reorderMembers(g.Members, strings.Split(*list, ","))
	if err != nil {
		return nil, err
	}
	res := linkOrderResult{Group: *group, Members: members}
	if strings.Join(members, ",") != strings.Join(g.Members, ",") {
		g.Members = members
		n.Normalize()
		if err := n.Validate(); err != nil {
			return nil, apperr.Wrap(apperr.Validation, "node.yaml после перестановки не проходит проверку", err)
		}
		if err := node.Save(ctx.Paths.Node(), n); err != nil {
			return nil, apperr.Wrap(apperr.Permission, "не удалось записать node.yaml", err)
		}
		res.Changed = true
	}
	res.NodeRevision, _ = n.Revision()
	return res, nil
}
