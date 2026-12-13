package main

// Shared Desktop + iOS compose evaluation loop (Evaluation-Loop-Driven Development).
//
// Offline contract test (runs in every `go test` CI run):
//
//	go test -run TestComposeEvalSuiteLoadsAndBuildsPrompts -v .
//
// Live LLM evaluation (runs every case in testdata/eval/compose_cases.json against
// the real shared `internal/compose` prompts via OpenAI / Gemini / etc.):
//
//	VOXT_EVAL_COMPOSE=1 go test -count=1 -timeout 10m -run TestEvalCompose -v .
//
// Optional environment variables:
//   - VOXT_EVAL_PRESET=openai|gemini|anthropic|... (default: auto-detect from env or VoxtNew Keychain)
//   - VOXT_EVAL_MODEL=gpt-4.1-mini (override preset default model)
//   - VOXT_EVAL_ONLY=zh-mono-para-1,zh-mono-para-2 (comma-separated case IDs)
//   - VOXT_EVAL_PREDICTION=1 (enable OpenAI Predicted Outputs A/B test on transcribe cases)
import (
	"context"
	"fmt"
	"os"
	"path/filepath"
	"slices"
	"sort"
	"strings"
	"testing"
	"time"

	"github.com/sgl-project/sglang-omni/Voxt/internal/compose"
	"github.com/sgl-project/sglang-omni/Voxt/internal/eval"
	"github.com/sgl-project/sglang-omni/Voxt/internal/llm"
	"github.com/sgl-project/sglang-omni/Voxt/internal/local"
	"github.com/sgl-project/sglang-omni/Voxt/internal/providers"
	"github.com/sgl-project/sglang-omni/Voxt/internal/secrets"
	"github.com/sgl-project/sglang-omni/Voxt/internal/settings"
)

func TestComposeEvalSuiteLoadsAndBuildsPrompts(t *testing.T) {
	set, err := eval.LoadPolish(filepath.Join("testdata", "eval"))
	if err != nil {
		t.Fatalf("LoadPolish: %v", err)
	}
	glossary := make([]compose.Term, 0, len(set.Dictionary))
	for _, term := range set.Dictionary {
		glossary = append(glossary, compose.Term{Term: term})
	}
	for _, c := range set.Cases {
		in := compose.Input{
			Task:           compose.Task(c.Task),
			Cleanup:        true,
			Structure:      c.Structure,
			MainLanguage:   c.Lang,
			TargetLanguage: c.TargetLang,
			Glossary:       glossary,
			Text:           c.Input,
		}
		if c.Lang == "zh" {
			in.OtherLanguages = []string{"en"}
		} else {
			in.OtherLanguages = []string{"zh"}
		}
		out, err := compose.Build(in)
		if err != nil {
			t.Fatalf("compose.Build(%s): %v", c.ID, err)
		}
		if strings.TrimSpace(out.System) == "" || strings.TrimSpace(out.User) == "" {
			t.Fatalf("compose.Build(%s): empty system or user prompt", c.ID)
		}
	}
}

func resolveEvalProvider() (settings.Provider, string, error) {
	want := strings.TrimSpace(os.Getenv("VOXT_EVAL_PRESET"))
	model := strings.TrimSpace(os.Getenv("VOXT_EVAL_MODEL"))

	tryPreset := func(id, envKey string) (settings.Provider, string, bool) {
		if want != "" && want != id {
			return settings.Provider{}, "", false
		}
		if envKey != "" {
			if k := strings.TrimSpace(os.Getenv(envKey)); k != "" {
				return settings.Provider{ID: id, Model: model}, k, true
			}
		}
		if k, err := secrets.Key(providers.Account(local.LLM, id), "").Get(); err == nil && strings.TrimSpace(k) != "" {
			return settings.Provider{ID: id, Model: model}, strings.TrimSpace(k), true
		}
		return settings.Provider{}, "", false
	}

	candidates := [][2]string{
		{"openai", "OPENAI_API_KEY"},
		{"gemini", "GEMINI_API_KEY"},
		{"anthropic", "ANTHROPIC_API_KEY"},
		{"openrouter", "OPENROUTER_API_KEY"},
		{"deepseek", "DEEPSEEK_API_KEY"},
		{"dashscope", "DASHSCOPE_API_KEY"},
	}
	for _, c := range candidates {
		if p, k, ok := tryPreset(c[0], c[1]); ok {
			return p, k, nil
		}
	}
	return settings.Provider{}, "", fmt.Errorf("no LLM API key found in env or VoxtNew Keychain (checked preset=%q)", want)
}

func TestEvalCompose(t *testing.T) {
	if os.Getenv("VOXT_EVAL_COMPOSE") != "1" {
		t.Skip("set VOXT_EVAL_COMPOSE=1 to run live compose evaluation against a real LLM")
	}
	prov, key, err := resolveEvalProvider()
	if err != nil {
		t.Fatalf("resolveEvalProvider: %v", err)
	}
	backend, err := providers.NewLLM(prov, key, nil)
	if err != nil {
		t.Fatalf("NewLLM: %v", err)
	}
	client := &llm.Client{Backend: backend}
	set, err := eval.LoadPolish(filepath.Join("testdata", "eval"))
	if err != nil {
		t.Fatalf("LoadPolish: %v", err)
	}

	onlyRaw := strings.TrimSpace(os.Getenv("VOXT_EVAL_ONLY"))
	var only []string
	if onlyRaw != "" {
		only = strings.Split(onlyRaw, ",")
	}
	glossary := make([]compose.Term, 0, len(set.Dictionary))
	for _, term := range set.Dictionary {
		glossary = append(glossary, compose.Term{Term: term})
	}

	tb := &table{head: []string{"case", "set", "ok", "para", "list", "ms", "ratio", "faults"}}
	var passed, total int
	var times []time.Duration

	for _, c := range set.Cases {
		if len(only) > 0 && !slices.Contains(only, c.ID) {
			continue
		}
		total++
		in := compose.Input{
			Task:           compose.Task(c.Task),
			Cleanup:        true,
			Structure:      c.Structure,
			MainLanguage:   c.Lang,
			TargetLanguage: c.TargetLang,
			Glossary:       glossary,
			Text:           c.Input,
		}
		if c.Lang == "zh" {
			in.OtherLanguages = []string{"en"}
		} else {
			in.OtherLanguages = []string{"zh"}
		}
		built, err := compose.Build(in)
		if err != nil {
			t.Fatalf("compose.Build(%s): %v", c.ID, err)
		}
		msgs := make([]llm.Message, 0, 2+len(built.History))
		msgs = append(msgs, llm.Message{Role: llm.System, Content: built.System})
		for _, h := range built.History {
			role := llm.User
			if h.Role == "assistant" {
				role = llm.Assistant
			}
			msgs = append(msgs, llm.Message{Role: role, Content: h.Content})
		}
		msgs = append(msgs, llm.Message{Role: llm.User, Content: built.User})

		var firstToken time.Duration
		start := time.Now()
		req := llm.Request{
			Messages:   msgs,
			Thinking:   &llm.Thinking{Mode: llm.ThinkOff},
			InputChars: len([]rune(c.Input)),
			OnDelta: func(string) {
				if firstToken == 0 {
					firstToken = time.Since(start)
				}
			},
		}
		if os.Getenv("VOXT_EVAL_PREDICTION") == "1" && c.Task == "transcribe" {
			req.Prediction = "<output>\n" + c.Input + "\n</output>"
		}

		ctx, cancel := context.WithTimeout(context.Background(), 30*time.Second)
		resp, err := client.Chat(ctx, req)
		lat := time.Since(start)
		cancel()
		if err != nil {
			tb.add(c.ID, c.Set, "ERR", "-", "-", lat.Milliseconds(), "-", err.Error())
			continue
		}
		times = append(times, lat)
		out := compose.CleanOutput(resp.Text, c.Input, false)
		v := eval.CheckPolish(c, out, "")
		okStr := "FAIL"
		if v.OK() {
			passed++
			okStr = "PASS"
		}
		tb.add(c.ID, c.Set, okStr, v.Paragraphs, v.ListItems, lat.Milliseconds(), fmt.Sprintf("%.2f", v.CompressionRatio), v.Faults())
		if !v.OK() {
			t.Logf("\n--- FAIL %s (%s) ---\nIN : %s\nOUT: %s\n", c.ID, v.Faults(), c.Input, out)
		}
	}

	sort.Slice(times, func(i, j int) bool { return times[i] < times[j] })
	var p50, p95 int64
	if len(times) > 0 {
		p50 = times[len(times)/2].Milliseconds()
		p95 = times[min(len(times)-1, (len(times)*95)/100)].Milliseconds()
	}
	t.Logf("\nCompose Eval Summary (preset=%s model=%s prediction=%s): %d/%d passed (%.1f%%) | p50=%dms p95=%dms\n%s",
		prov.ID, prov.Model, os.Getenv("VOXT_EVAL_PREDICTION"), passed, total, float64(passed)*100/float64(max(total, 1)), p50, p95, tb.String())
}
