package runtime

import "testing"

// 仍由同一个控制协议解释主模型输出，拒绝多余字段、越权目标及歧义引用。
func TestT2204(t *testing.T) {
	t.Run("model_protocols", func(t *testing.T) {
		t.Run("reject", TestTaskActionReject)
		t.Run("three_fields", TestTaskActionRoundTrip)
		t.Run("scope", TestTaskActionScope)
		t.Run("delivery", TestTaskActionDelivery)
	})
}
