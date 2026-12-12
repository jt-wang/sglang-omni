package voxtcore

import (
	"context"
	"strings"
	"testing"

	"github.com/sgl-project/sglang-omni/Voxt/internal/llm"
)

type thinkingCaptureChatter struct {
	fn func(ctx context.Context, req llm.Request) (llm.Response, error)
}

func (f thinkingCaptureChatter) Chat(ctx context.Context, req llm.Request) (llm.Response, error) {
	return f.fn(ctx, req)
}

func TestShortTranscribeThinkingRespectsProvidersAndExplicitThinkingModels(t *testing.T) {
	run := func(preset, model, text string) *llm.Thinking {
		var captured *llm.Thinking
		backend := thinkingCaptureChatter{fn: func(ctx context.Context, req llm.Request) (llm.Response, error) {
			captured = req.Thinking
			return llm.Response{Text: "<output>ok</output>"}, nil
		}}
		_, err := transcribe(context.Background(), backend, nil, ProcessRequest{
			Task:         "transcribe",
			Text:         text,
			MainLanguage: "en",
			Provider:     Provider{Preset: preset, Model: model},
			Feature:      Feature{Cleanup: true},
		})
		if err != nil {
			t.Fatalf("transcribe failed: %v", err)
		}
		return captured
	}

	// Known preset + standard model + short text -> ThinkOff.
	if got := run("openai", "gpt-5-mini", "uh hello world"); got == nil || got.Mode != llm.ThinkOff {
		t.Fatalf("expected ThinkOff for short transcribe on known preset, got %+v", got)
	}
	// Custom OpenAI-compatible server -> nil (never send unexpected thinking field).
	if got := run("custom", "local-model", "uh hello world"); got != nil {
		t.Fatalf("expected nil thinking for custom provider, got %+v", got)
	}
	// Explicit reasoning/thinking models -> nil (respect user choice).
	for _, model := range []string{"deepseek-reasoner", "o1", "o3-mini", "o4-mini", "qwq-32b", "qwen3-thinking"} {
		if got := run("deepseek", model, "uh hello world"); got != nil {
			t.Fatalf("expected nil thinking for explicit thinking model %q, got %+v", model, got)
		}
	}
	// Long text (>= ShortThinkingOffUnder) -> nil.
	if got := run("openai", "gpt-5-mini", strings.Repeat("word ", 80)); got != nil {
		t.Fatalf("expected nil thinking for long transcribe, got %+v", got)
	}
}
