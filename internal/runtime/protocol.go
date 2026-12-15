package runtime

import (
	"context"
	"errors"
)

// DevInvocation has no product audience or tool grant.
type DevInvocation struct {
	Actor, Key, Text string
	Version          int
}

func Invoke(ctx context.Context, model ModelInterface, in DevInvocation, emit func(ModelDelta) error) (ModelEnd, error) {
	if in.Actor != "local-developer" || in.Version != 1 || in.Key == "" || ctx.Err() != nil {
		return ModelEnd{}, errors.New("invalid_invocation")
	}
	a := NewAgent(model)
	a.toolsEnabled = false
	a.inputKey = in.Key
	ends, err := a.RunAgent(ctx, in.Text, TurnContext{}, emit)
	if len(ends) != 1 {
		if err == nil {
			err = errors.New("invalid_model_result")
		}
		return ModelEnd{}, err
	}
	return ends[0], err
}
