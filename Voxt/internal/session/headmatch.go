package session

import "github.com/sgl-project/sglang-omni/Voxt/internal/compose"

type spokenWord = compose.SpokenWord
type headChange = compose.HeadChange

func spokenWords(text string) []spokenWord {
	return compose.SpokenWords(text)
}

func headChanges(old []spokenWord, oldText, text string) ([]headChange, bool) {
	return compose.HeadChanges(old, oldText, text)
}

func putRight(answer, final string, old []spokenWord, changes []headChange) (string, bool) {
	return compose.PutRight(answer, final, old, changes)
}

func tailAfter(live, final string) (string, bool) {
	return compose.TailAfter(live, final)
}

func joinSpeech(a, b string) string {
	return compose.JoinSpeech(a, b)
}
