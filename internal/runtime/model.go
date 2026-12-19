package runtime

import (
	"context"
	"crypto/rand"
	"crypto/sha256"
	"encoding/json"
	"errors"
	"fmt"
	"os"
	"regexp"
	"strings"
	"sync"
	"sync/atomic"
	"time"
	"unicode"
	"unicode/utf8"

	"github.com/Zhaottth/HiSuda/internal/desktop"
)

const (
	DevModel      = "gpt-6.3-astra"
	DevVersion    = "openai-astra-chat-low-v1"
	DevKey        = "HISUDA_OPENAI_TEST_KEY"
	MaxInputBytes = 1024
)

type ModelInterface interface {
	Complete(context.Context, *ModelRequest) (ModelReply, error)
	Stream(context.Context, *ModelRequest, func(ModelDelta) error) (ModelEnd, error)
}

type ModelDelta struct {
	ItemID string
	Index  int
	Text   string
	At     time.Time
}

type TerminationReason string

const (
	TerminationNone         TerminationReason = ""
	TerminationUserCanceled TerminationReason = "user_canceled"
	TerminationTimeout      TerminationReason = "timeout"
	TerminationRevoked      TerminationReason = "revoked"
)

// TerminationError carries a typed termination reason while preserving
// context.Canceled / context.DeadlineExceeded and provider error matching.
type TerminationError struct {
	Reason TerminationReason
	Err    error
}

func (e *TerminationError) Error() string {
	if e.Err != nil {
		return e.Err.Error()
	}
	return string(e.Reason)
}

func (e *TerminationError) Unwrap() []error {
	base := context.Canceled
	if e.Reason == TerminationTimeout {
		base = context.DeadlineExceeded
	}
	if e.Err == nil {
		return []error{base}
	}
	if errors.Is(e.Err, base) {
		return []error{e.Err}
	}
	return []error{e.Err, base}
}

func TerminationReasonOf(err error) TerminationReason {
	if err == nil {
		return TerminationNone
	}
	var te *TerminationError
	if errors.As(err, &te) && te.Reason != TerminationNone {
		return te.Reason
	}
	var me *ModelError
	if errors.As(err, &me) {
		switch me.Code {
		case "canceled":
			return TerminationUserCanceled
		case "total_timeout", "connect_timeout", "tool_timeout":
			return TerminationTimeout
		case "revoked":
			return TerminationRevoked
		}
	}
	if errors.Is(err, context.DeadlineExceeded) {
		return TerminationTimeout
	}
	if errors.Is(err, context.Canceled) {
		return TerminationUserCanceled
	}
	return TerminationNone
}

// CancellationScope is the in-process unified cancellation and deadline token
// passed across RunAgent, providers, and tools. The first termination wins.
type CancellationScope struct {
	ctx      context.Context
	cancel   context.CancelCauseFunc
	dcancel  context.CancelFunc
	deadline time.Time
	mu       sync.Mutex
	reason   TerminationReason
	closed   bool
}

func NewCancellationScope(parent context.Context, deadline time.Time) *CancellationScope {
	if parent == nil {
		parent = context.Background()
	}
	dctx := parent
	dcancel := func() {}
	if !deadline.IsZero() {
		// Never install a competing duplicate timer when parent already has
		// an equal or earlier deadline.
		if pd, ok := parent.Deadline(); !ok || deadline.Before(pd) {
			dctx, dcancel = context.WithDeadlineCause(parent, deadline, &TerminationError{
				Reason: TerminationTimeout,
				Err:    context.DeadlineExceeded,
			})
		}
	}
	ctx, cancel := context.WithCancelCause(dctx)
	eff, _ := ctx.Deadline()
	return &CancellationScope{ctx: ctx, cancel: cancel, dcancel: dcancel, deadline: eff}
}

func (s *CancellationScope) Context() context.Context { return s.ctx }

func (s *CancellationScope) Deadline() (time.Time, bool) {
	return s.deadline, !s.deadline.IsZero()
}

func (s *CancellationScope) Child(deadline time.Time) *CancellationScope {
	return NewCancellationScope(s.ctx, deadline)
}

func (s *CancellationScope) Cancel(reason TerminationReason) {
	if s == nil {
		return
	}
	if reason == TerminationNone {
		reason = TerminationUserCanceled
	}
	s.mu.Lock()
	if s.closed {
		s.mu.Unlock()
		return
	}
	s.cancel(&TerminationError{Reason: reason, Err: context.Canceled})
	if s.reason == TerminationNone {
		s.reason = reasonFromContext(s.ctx)
	}
	s.mu.Unlock()
}

func (s *CancellationScope) CancelUser() { s.Cancel(TerminationUserCanceled) }

func (s *CancellationScope) Revoke() { s.Cancel(TerminationRevoked) }

// Close releases scope timers after normal completion without turning a
// completed scope into a canceled one.
func (s *CancellationScope) Close() {
	if s == nil {
		return
	}
	s.mu.Lock()
	if !s.closed {
		if s.reason == TerminationNone {
			s.reason = reasonFromContext(s.ctx)
		}
		s.closed = true
	}
	s.mu.Unlock()
	s.cancel(nil)
	s.dcancel()
}

func (s *CancellationScope) Reason() TerminationReason {
	if s == nil {
		return TerminationNone
	}
	s.mu.Lock()
	defer s.mu.Unlock()
	if s.reason != TerminationNone {
		return s.reason
	}
	if s.closed {
		return TerminationNone
	}
	return reasonFromContext(s.ctx)
}

func (s *CancellationScope) Err() error {
	return terminationErr(s.Reason(), nil)
}

func reasonFromContext(ctx context.Context) TerminationReason {
	if ctx == nil || ctx.Err() == nil {
		return TerminationNone
	}
	if reason := TerminationReasonOf(context.Cause(ctx)); reason != TerminationNone {
		return reason
	}
	return TerminationReasonOf(ctx.Err())
}

func terminationErr(reason TerminationReason, cause error) error {
	if reason == TerminationNone {
		return cause
	}
	if cause == nil {
		if reason == TerminationTimeout {
			cause = context.DeadlineExceeded
		} else {
			cause = context.Canceled
		}
	}
	return &TerminationError{Reason: reason, Err: cause}
}

type ModelEnd struct {
	ModelReply
	State                string
	Termination          TerminationReason
	First, Last          time.Time
	Fragments, TextReads int
}

type ModelError struct{ Code string }

func (e *ModelError) Error() string { return e.Code }

type Usage struct {
	State         string
	Input, Output int
	CachedInput   int // subset of Input, meaningful only when CacheKnown
	CacheKnown    bool
}

type ModelReply struct {
	RequestID, ProviderRequestID, CompletionID, Model string
	Text, FinishReason                                string
	Call                                              ToolCall
	Usage                                             Usage
}

// ModelRequest is a single-use permit. Public output needs a separate release check.
type ModelRequest struct {
	spec       ModelSpec
	claimed    *atomic.Bool
	dispatched bool // Set only after the reservation and dispatch transaction committed.
}

func DevAccount(key string) string {
	return fmt.Sprintf("%x", sha256.Sum256([]byte(strings.TrimSpace(key))))
}

type ModelSpec struct {
	Observation                                                     *ScreenObservation `json:"-"`
	Account                                                         string
	RequestID, RootID, RunID, Purpose, ModelRef, ModelConfigVersion string
	InputIDs                                                        []string
	SourceSnapshotRef, RequestSourceManifestRef                     string
	AudienceScopeRef, ReleaseManifestRef                            string
	Messages                                                        []Message
	ToolSpecs                                                       []ToolSpec
	OutputLimit                                                     int
	Deadline                                                        time.Time
	OutputMode, ResponseSchema                                      string
	WindowRef                                                       string `json:",omitempty"`
	ClosedPairs                                                     int    `json:",omitempty"`
}

// 仅持有设备许可的工作回合或独立 Skydive 会话携带画面，不写入持久请求。
type ScreenObservation struct {
	Targets         []desktop.Control
	FrameID         string
	Device          string
	Epoch, Sequence int64
	Continuous      bool
	PNG             []byte
}

type Message struct {
	Role       string   `json:"role"`
	Content    string   `json:"content"`
	Call       ToolCall `json:"call,omitzero"`
	ToolCallID string   `json:"tool_call_id,omitempty"`
}

func NewDevRequest(text string) (*ModelRequest, error) {
	if strings.TrimSpace(text) == "" || len(text) > MaxInputBytes || !utf8.ValidString(text) {
		return nil, &ModelError{"invalid_input"}
	}
	id := newID()
	return newRequest(id, id, []string{id + "/input"}, []Message{{Role: "user", Content: text}}), nil
}

func newID() string {
	var nonce [16]byte
	rand.Read(nonce[:])
	return fmt.Sprintf("%x", nonce)
}

func newRequest(id, run string, inputs []string, messages []Message) *ModelRequest {
	return &ModelRequest{claimed: new(atomic.Bool), spec: ModelSpec{
		Account: DevAccount(os.Getenv(DevKey)), RequestID: id, RootID: run, RunID: run, Purpose: "dev_chat", ModelRef: DevModel, ModelConfigVersion: DevVersion,
		InputIDs: inputs, SourceSnapshotRef: id + "/source", RequestSourceManifestRef: id + "/manifest",
		Messages: messages, OutputLimit: 512, Deadline: time.Now().Add(45 * time.Second), OutputMode: "text",
	}}
}

func (r *ModelRequest) Claim() (ModelSpec, error) {
	if r == nil || r.spec.RequestID == "" || !r.claimed.CompareAndSwap(false, true) {
		return ModelSpec{}, &ModelError{"invalid_permit"}
	}
	return r.spec, nil
}

// ClaimDispatch shares Claim's single-use latch. In-memory developer requests
// have no reservation and cannot be sent through a metered SDK adapter.
func (r *ModelRequest) ClaimDispatch() (ModelSpec, error) {
	if r == nil || !r.dispatched {
		return ModelSpec{}, &ModelError{"dispatch_required"}
	}
	return r.Claim()
}

// Check a routed adapter before preparing an Effect. The final dispatch must
// check the pinned account and profile again, including after a queue wake.
func (a *AgentState) startModel(ctx context.Context, req *ModelRequest) (attempt, error) {
	if route, ok := a.model.(interface{ ValidateModel(ModelSpec) error }); ok {
		if a.store == nil && (a.restricted != req || !req.dispatched) {
			return attempt{}, &ModelError{"dispatch_required"}
		}
		if err := route.ValidateModel(req.spec); err != nil {
			return attempt{}, err
		}
	}
	return a.store.startModel(ctx, req)
}

const predictionPurpose = "composer_prediction"

// Conservative plain text boundary: reject mixed actions, links, private identifiers
// and protocols, even when the provider labels them as a question.
var unsafeQuestion = regexp.MustCompile(`(?i)(https?|www\.|[<>@/\\{}\[\]` + "\x60" + `#=:：]|[0-9]{5}|验证码|密码|密钥|令牌|授权|付款|支付|删除|同意|确认|转账|批准|执行|发送|联系|帮我发|订购|购买|扣款|汇款|转发|答应|允许|承诺|清空|下单|代付|转钱|删掉|签署|发给|买下|发邮件|\b(yes|approve|authorize|confirm|accept|agree|transfer|delete|remove|unsubscribe|pay|purchase|execute|send|forward|email|contact|password|secret|token|pin|otp|buy|charge|wire|erase|wipe|refund)\b)`)

func predictionText(body string) (string, string) {
	if !utf8.ValidString(body) || len(body) > 1024 || !json.Valid([]byte(body)) {
		return "", "invalid_output"
	}
	d := json.NewDecoder(strings.NewReader(body))
	open, _ := d.Token()
	key, _ := d.Token()
	if open != json.Delim('{') || key != "suggestion" {
		return "", "invalid_output"
	}
	var s *string
	if d.Decode(&s) != nil || d.More() {
		return "", "invalid_output"
	}
	if s == nil {
		return "", "no_suggestion"
	}
	v := *s
	n := utf8.RuneCountInString(v)
	if n < 2 || n > 48 || strings.TrimSpace(v) != v || strings.IndexFunc(v, func(c rune) bool {
		return !unicode.IsPrint(c) || c == utf8.RuneError
	}) >= 0 {
		return "", "invalid_output"
	}
	stem := strings.TrimRight(v, "?？؟")
	if utf8.RuneCountInString(stem) != n-1 || strings.ContainsAny(stem, "?!。？！;；؟") ||
		unsafeQuestion.MatchString(v) || strings.IndexFunc(stem, unicode.IsLetter) < 0 {
		return "", "unsafe"
	}
	return v, "ready"
}

func sealedPrediction(spec ModelSpec) *ModelRequest {
	return &ModelRequest{claimed: new(atomic.Bool), spec: spec}
}
