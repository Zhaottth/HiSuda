package runtime

import (
	"context"
	"crypto/rand"
	"fmt"
	"io"
	"os"
	"strings"
	"sync/atomic"
	"time"
	"unicode/utf8"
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

type ModelEnd struct {
	ModelReply
	State                string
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

// ModelRequest is a single-use developer permit with no public audience.
type ModelRequest struct {
	spec    ModelSpec
	claimed *atomic.Bool
}

type ModelSpec struct {
	RequestID, RootID, RunID, Purpose, ModelRef, ModelConfigVersion string
	InputIDs                                                        []string
	SourceSnapshotRef, RequestSourceManifestRef                     string
	AudienceScopeRef, ReleaseManifestRef                            string
	Messages                                                        []Message
	ToolSpecs                                                       []ToolSpec
	OutputLimit                                                     int
	Deadline                                                        time.Time
	OutputMode, ResponseSchema                                      string
}

type Message struct {
	Role       string   `json:"role"`
	Content    string   `json:"content"`
	Call       ToolCall `json:"call,omitzero"`
	ToolCallID string   `json:"tool_call_id,omitempty"`
}

// ReadDevConfig accepts only the fixed local profile and an environment reference.
// A configuration file cannot select a network destination or a different secret.
func ReadDevConfig(path string) error {
	f, err := os.Open(path)
	if err != nil {
		return &ModelError{"missing_config"}
	}
	defer f.Close()
	b, err := io.ReadAll(io.LimitReader(f, 1025))
	if err != nil || len(b) > 1024 {
		return &ModelError{"invalid_config"}
	}
	lines := strings.Split(strings.TrimSpace(strings.ReplaceAll(string(b), "\r\n", "\n")), "\n")
	if len(lines) != 3 || lines[0] != "[models]" ||
		lines[1] != `config_version = "`+DevVersion+`"` ||
		lines[2] != `key_ref = "env:`+DevKey+`"` {
		return &ModelError{"invalid_config"}
	}
	return nil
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
		RequestID: id, RootID: run, RunID: run, Purpose: "dev_chat", ModelRef: DevModel, ModelConfigVersion: DevVersion,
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
