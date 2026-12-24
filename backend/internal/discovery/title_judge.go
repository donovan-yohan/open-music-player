package discovery

import (
	"bytes"
	"context"
	"encoding/json"
	"errors"
	"fmt"
	"io"
	"net/http"
	"strings"
	"sync/atomic"
	"time"
)

const (
	// DefaultTitleJudgeTimeout bounds the wait a search can add for the model.
	DefaultTitleJudgeTimeout = 900 * time.Millisecond

	minTitleConfidence    = 0.7
	maxTitleAnswerBytes   = 64 << 10
	titleJudgeRestPeriod  = 5 * time.Minute
	titleJudgeInstruction = "Which text names the music artist (the performer), as opposed to the song title? The uploader is often a re-uploader, not the artist."
)

var errTitleJudgeResting = errors.New("title model paused after a refusal")

// DecisionTitleJudgeConfig points at a System One decision endpoint, such as
// Command Code's /provider/v1/systemone.
type DecisionTitleJudgeConfig struct {
	Enabled bool
	BaseURL string
	Model   string
	APIKey  string
	Client  *http.Client
}

// DecisionTitleJudge asks a decision model, which returns a choice and its
// probability instead of generated text.
type DecisionTitleJudge struct {
	endpoint  string
	model     string
	apiKey    string
	client    *http.Client
	restUntil atomic.Int64
}

// NewDecisionTitleJudge returns nil when the model is off or incomplete.
func NewDecisionTitleJudge(cfg DecisionTitleJudgeConfig) *DecisionTitleJudge {
	base := strings.TrimRight(strings.TrimSpace(cfg.BaseURL), "/")
	if !cfg.Enabled || base == "" || cfg.Model == "" || cfg.APIKey == "" {
		return nil
	}
	client := cfg.Client
	if client == nil {
		// Never forward the key to a redirect target.
		client = &http.Client{CheckRedirect: func(*http.Request, []*http.Request) error { return http.ErrUseLastResponse }}
	}
	return &DecisionTitleJudge{endpoint: base + "/systemone", model: cfg.Model, apiKey: cfg.APIKey, client: client}
}

type decisionQuestion struct {
	Type         string            `json:"type"`
	Instructions string            `json:"instructions"`
	Criteria     map[string]string `json:"criteria"`
}

// ArtistSecond sends one title per request; sharing a request between titles
// measurably lowers accuracy on song-first titles.
func (j *DecisionTitleJudge) ArtistSecond(ctx context.Context, question TitleQuestion) (bool, bool, error) {
	if time.Now().UnixNano() < j.restUntil.Load() {
		return false, false, errTitleJudgeResting
	}
	body, err := json.Marshal(map[string]interface{}{
		"model": j.model,
		"state": "Upload title: " + question.Title + "\nUploader: " + question.Uploader,
		"questions": map[string]decisionQuestion{"artist": {
			Type: "choice", Instructions: titleJudgeInstruction,
			Criteria: map[string]string{"first": question.First, "second": question.Second},
		}},
	})
	if err != nil {
		return false, false, err
	}
	request, err := http.NewRequestWithContext(ctx, http.MethodPost, j.endpoint, bytes.NewReader(body))
	if err != nil {
		return false, false, err
	}
	request.Header.Set("Authorization", "Bearer "+j.apiKey)
	request.Header.Set("Content-Type", "application/json")
	response, err := j.client.Do(request)
	if err != nil {
		return false, false, fmt.Errorf("title model request: %w", err)
	}
	defer response.Body.Close()
	if response.StatusCode != http.StatusOK {
		switch response.StatusCode {
		case http.StatusUnauthorized, http.StatusPaymentRequired, http.StatusForbidden, http.StatusTooManyRequests:
			j.restUntil.Store(time.Now().Add(titleJudgeRestPeriod).UnixNano())
		}
		return false, false, fmt.Errorf("title model returned HTTP %d", response.StatusCode)
	}
	var reply struct {
		Answers map[string]struct {
			Choice        string             `json:"choice"`
			Probabilities map[string]float64 `json:"probabilities"`
		} `json:"answers"`
	}
	if err := json.NewDecoder(io.LimitReader(response.Body, maxTitleAnswerBytes)).Decode(&reply); err != nil {
		return false, false, fmt.Errorf("decode title model answer: %w", err)
	}
	answer := reply.Answers["artist"]
	if answer.Choice != "first" && answer.Choice != "second" {
		return false, false, errors.New("title model gave no usable choice")
	}
	return answer.Choice == "second", answer.Probabilities[answer.Choice] >= minTitleConfidence, nil
}
