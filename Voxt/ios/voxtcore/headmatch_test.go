package voxtcore

import (
	"encoding/json"
	"testing"
)

func TestCallHeadMatchReusesDesktopMatcherSemantics(t *testing.T) {
	var calls Calls

	// Punctuation / filler-only change reuses the precomputed answer directly.
	p1, _ := json.Marshal(HeadMatchRequest{
		SpeculatedRaw:    "呃，明天下午三点开会",
		FinalRaw:         "明天下午三点开会。",
		SpeculatedAnswer: "明天下午 15:00 开会。",
	})
	r1, err1 := decodeReply[HeadMatchResult](t, calls.Call("hm1", MethodHeadMatch, p1))
	if err1 != nil || !r1.Matched || r1.Text != "明天下午 15:00 开会。" {
		t.Fatalf("expected direct reuse, got %+v err=%+v", r1, err1)
	}

	// Self-correction cue forces a fresh cleanup (no stale reuse).
	p2, _ := json.Marshal(HeadMatchRequest{
		SpeculatedRaw:    "明天下午开会",
		FinalRaw:         "明天下午，不对，后天下午开会",
		SpeculatedAnswer: "明天下午开会。",
	})
	r2, err2 := decodeReply[HeadMatchResult](t, calls.Call("hm2", MethodHeadMatch, p2))
	if err2 != nil || r2.Matched {
		t.Fatalf("expected self-correction cue to reject reuse, got %+v err=%+v", r2, err2)
	}

	// Single-word tail correction patches cleanly via PutRight.
	p3, _ := json.Marshal(HeadMatchRequest{
		SpeculatedRaw:    "please send the report to alice",
		FinalRaw:         "please send the report to bob",
		SpeculatedAnswer: "Please send the report to alice.",
	})
	r3, err3 := decodeReply[HeadMatchResult](t, calls.Call("hm3", MethodHeadMatch, p3))
	if err3 != nil || !r3.Matched || r3.Text != "Please send the report to bob." {
		t.Fatalf("expected PutRight word patch, got %+v err=%+v", r3, err3)
	}
}
