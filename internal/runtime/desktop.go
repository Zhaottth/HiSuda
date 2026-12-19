package runtime

import (
	"context"
	"errors"
	"sync/atomic"
)

// 旧的示范和 Skydive 回合只读。只有领取私聊子任务的 Agent 可绑定电脑。
func RunVisualTurn(ctx context.Context, model ModelInterface, s ModelSpec) (ModelEnd, error) {
	return NewAgent(model).RunVisualTurn(ctx, s)
}

func (a *AgentState) RunVisualTurn(ctx context.Context, s ModelSpec) (ModelEnd, error) {
	invalid := errors.New("invalid_visual_scope")
	a.toolsEnabled = a.computer != nil
	if a.computer != nil {
		// 每步取帧后才生成带帧号的工具，禁止客户端预置截图或更换工具。
		if a.store == nil || !a.store.child || a.dm == nil || a.dm.child == nil || !a.dm.child.computer ||
			a.inputKey == "" || s.Purpose != "work" || s.Observation != nil || len(s.ToolSpecs) != 0 || a.restricted != nil {
			return ModelEnd{}, invalid
		}
		ctx, cancel := context.WithCancel(context.WithValue(ctx, computerScope{}, a.computer.worker))
		defer cancel()
		go a.computer.watch(ctx, cancel)
		return a.visualResult(ctx, a.inputKey)
	}
	if (s.Purpose != "work" && s.Purpose != "skydive") || s.Observation == nil || len(s.Messages) != 1 || len(s.InputIDs) != 1 || len(s.ToolSpecs) != 0 || s.RequestID == "" {
		return ModelEnd{}, invalid
	}
	a.restricted = &ModelRequest{dispatched: true, claimed: new(atomic.Bool), spec: s}
	return a.visualResult(ctx, s.Messages[0].Content)
}

func (a *AgentState) visualResult(ctx context.Context, source string) (ModelEnd, error) {
	result, e := a.RunAgent(ctx, source, TurnContext{}, nil)
	if e != nil {
		if len(result) > 0 {
			return result[len(result)-1], e
		}
		return ModelEnd{}, e
	}
	if len(result) != 1 {
		return ModelEnd{}, errors.New("visual_unconfirmed")
	}
	return result[0], nil
}
