package voxtcore

import "github.com/sgl-project/sglang-omni/Voxt/internal/compose"

const MethodHeadMatch = "headmatch"

// HeadMatchRequest asks the shared compose HeadMatch engine whether a
// speculative cleanup produced for SpeculatedRaw can be reused (or minimally
// word-patched) for FinalRaw.
type HeadMatchRequest struct {
	SpeculatedRaw    string `json:"speculatedRaw"`
	FinalRaw         string `json:"finalRaw"`
	SpeculatedAnswer string `json:"speculatedAnswer"`
}

type HeadMatchResult struct {
	Matched bool   `json:"matched"`
	Text    string `json:"text,omitempty"`
}

func HeadMatch(req HeadMatchRequest) HeadMatchResult {
	patched, ok := compose.ApplyHeadMatch(req.SpeculatedRaw, req.FinalRaw, req.SpeculatedAnswer)
	if !ok {
		return HeadMatchResult{Matched: false}
	}
	return HeadMatchResult{Matched: true, Text: patched}
}
