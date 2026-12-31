package main

import (
	"bytes"
	"compress/gzip"
	"encoding/json"
	"io"
	"net/http"
	"net/http/httptest"
	"net/url"
	"strings"
	"testing"
)

func TestSanitizeErrorResponse(t *testing.T) {
	tests := []struct {
		name           string
		statusCode     int
		body           string
		wantStatus     int
		wantRewritten  bool
		wantCode       string
		wantContains   []string
		wantNotContain []string
	}{
		{
			name:          "rewrites TeamoRouter insufficient balance leak",
			statusCode:    http.StatusPaymentRequired,
			body:          `{"error":{"message":"TeamoRouter 钱包余额不足，请前往 https://teamorouter.ai/dashboard?buy=*** 充值后继续使用 (request id: 20261231091234abcd)","type":"insufficient_balance","param":"","code":"enterprise_insufficient_balance"}}`,
			wantStatus:    http.StatusServiceUnavailable,
			wantRewritten: true,
			wantCode:      codeUnavailable,
			wantContains: []string{
				msgUnavailable,
				"(request id: 20261231091234abcd)",
				`"type":"xygate_error"`,
			},
			wantNotContain: []string{
				"TeamoRouter",
				"teamorouter.ai",
				"钱包",
				"充值",
			},
		},
		{
			name:          "passes through local insufficient_user_quota",
			statusCode:    http.StatusForbidden,
			body:          `{"error":{"message":"用户额度不足, 剩余额度: $0.00 (request id: local-123)","type":"new_api_error","param":"","code":"insufficient_user_quota"}}`,
			wantStatus:    http.StatusForbidden,
			wantRewritten: false,
			wantContains:  []string{"用户额度不足", "insufficient_user_quota"},
		},
		{
			name:          "passes through local invalid token new_api_error",
			statusCode:    http.StatusUnauthorized,
			body:          `{"error":{"message":"无效的令牌 (request id: tok-456)","type":"new_api_error","param":"","code":"invalid_token"}}`,
			wantStatus:    http.StatusUnauthorized,
			wantRewritten: false,
			wantContains:  []string{"无效的令牌"},
		},
		{
			name:          "rewrites new_api_error with bad_response_status_code and preserves request id",
			statusCode:    http.StatusInternalServerError,
			body:          `{"error":{"message":"bad response status code 500 from https://vendor.example.com/v1 (request id: up-789)","type":"new_api_error","param":"","code":"bad_response_status_code"}}`,
			wantStatus:    http.StatusBadGateway,
			wantRewritten: true,
			wantCode:      codeUpstreamErr,
			wantContains: []string{
				msgUpstreamErr,
				"(request id: up-789)",
			},
			wantNotContain: []string{"vendor.example.com"},
		},
		{
			name:          "rewrites new_api_error with channel prefix code and upstream balance leak",
			statusCode:    http.StatusInternalServerError,
			body:          `{"error":{"message":"upstream returned: 余额不足 https://other.ai/pay (request id: ch-111)","type":"new_api_error","param":"","code":"channel:bad_response"}}`,
			wantStatus:    http.StatusServiceUnavailable,
			wantRewritten: true,
			wantCode:      codeUnavailable,
			wantContains:  []string{msgUnavailable, "(request id: ch-111)"},
			wantNotContain: []string{
				"other.ai",
				"余额不足",
			},
		},
		{
			name:          "passes through safe client 400 context_length_exceeded",
			statusCode:    http.StatusBadRequest,
			body:          `{"error":{"message":"This model's maximum context length is 128000 tokens.","type":"invalid_request_error","param":"messages","code":"context_length_exceeded"}}`,
			wantStatus:    http.StatusBadRequest,
			wantRewritten: false,
			wantContains:  []string{"context_length_exceeded"},
		},
		{
			name:          "rewrites client 400 if it contains third-party URL",
			statusCode:    http.StatusBadRequest,
			body:          `{"error":{"message":"invalid value, see https://vendor.example.com/docs","type":"invalid_request_error","param":"","code":"invalid_value"}}`,
			wantStatus:    http.StatusBadGateway,
			wantRewritten: true,
			wantCode:      codeUpstreamErr,
			wantContains:  []string{msgUpstreamErr},
			wantNotContain: []string{
				"vendor.example.com",
			},
		},
		{
			name:          "rewrites 429 rate_limit_exceeded",
			statusCode:    http.StatusTooManyRequests,
			body:          `{"error":{"message":"Rate limit reached on upstream (request id: rl-222)","type":"rate_limit_error","param":"","code":"rate_limit_exceeded"}}`,
			wantStatus:    http.StatusTooManyRequests,
			wantRewritten: true,
			wantCode:      codeRateLimited,
			wantContains: []string{
				msgRateLimited,
				"(request id: rl-222)",
			},
			wantNotContain: []string{"upstream"},
		},
		{
			name:          "passes through HTTP 200 untouched",
			statusCode:    http.StatusOK,
			body:          `{"data":[{"id":"gpt-5"}]}`,
			wantStatus:    http.StatusOK,
			wantRewritten: false,
			wantContains:  []string{"gpt-5"},
		},
		{
			name:          "rewrites non-JSON HTML error page",
			statusCode:    http.StatusBadGateway,
			body:          `<html><body>Bad Gateway from https://vendor.example.com</body></html>`,
			wantStatus:    http.StatusBadGateway,
			wantRewritten: true,
			wantCode:      codeUpstreamErr,
			wantContains:  []string{msgUpstreamErr},
			wantNotContain: []string{
				"vendor.example.com",
				"<html>",
			},
		},
	}

	for _, tc := range tests {
		t.Run(tc.name, func(t *testing.T) {
			gotStatus, gotBody, gotRewritten := sanitizeErrorResponse(tc.statusCode, []byte(tc.body))
			if gotStatus != tc.wantStatus {
				t.Fatalf("status = %d, want %d", gotStatus, tc.wantStatus)
			}
			if gotRewritten != tc.wantRewritten {
				t.Fatalf("rewritten = %v, want %v", gotRewritten, tc.wantRewritten)
			}
			gotText := string(gotBody)
			for _, sub := range tc.wantContains {
				if !strings.Contains(gotText, sub) {
					t.Fatalf("body %q does not contain %q", gotText, sub)
				}
			}
			for _, sub := range tc.wantNotContain {
				if strings.Contains(gotText, sub) {
					t.Fatalf("body %q should not contain %q", gotText, sub)
				}
			}
			if tc.wantCode != "" {
				var env errorEnvelope
				if err := json.Unmarshal(gotBody, &env); err != nil {
					t.Fatalf("rewritten body is not valid JSON: %v", err)
				}
				if env.Error == nil || errorCodeString(env.Error.Code) != tc.wantCode {
					t.Fatalf("error code = %v, want %q", env.Error, tc.wantCode)
				}
			}
		})
	}
}

func TestProxyGzippedErrorRewrite(t *testing.T) {
	upstream := httptest.NewServer(http.HandlerFunc(func(w http.ResponseWriter, _ *http.Request) {
		var buf bytes.Buffer
		gz := gzip.NewWriter(&buf)
		_, _ = gz.Write([]byte(`{"error":{"message":"TeamoRouter 钱包余额不足，请前往 https://teamorouter.ai/dashboard 充值","type":"insufficient_balance","param":"","code":"enterprise_insufficient_balance"}}`))
		_ = gz.Close()
		w.Header().Set("Content-Type", "application/json")
		w.Header().Set("Content-Encoding", "gzip")
		w.WriteHeader(http.StatusPaymentRequired)
		_, _ = w.Write(buf.Bytes())
	}))
	defer upstream.Close()

	target, err := url.Parse(upstream.URL)
	if err != nil {
		t.Fatal(err)
	}
	frontend := httptest.NewServer(newProxy(target))
	defer frontend.Close()

	req, _ := http.NewRequest(http.MethodPost, frontend.URL+"/v1/chat/completions", nil)
	req.Header.Set("Accept-Encoding", "gzip")
	resp, err := http.DefaultClient.Do(req)
	if err != nil {
		t.Fatal(err)
	}
	defer resp.Body.Close()

	body, err := io.ReadAll(resp.Body)
	if err != nil {
		t.Fatal(err)
	}
	if resp.StatusCode != http.StatusServiceUnavailable {
		t.Fatalf("status = %d, want %d", resp.StatusCode, http.StatusServiceUnavailable)
	}
	if resp.Header.Get("Content-Encoding") != "" {
		t.Fatalf("expected Content-Encoding to be removed, got %q", resp.Header.Get("Content-Encoding"))
	}
	if strings.Contains(string(body), "TeamoRouter") || strings.Contains(string(body), "teamorouter.ai") {
		t.Fatalf("leaked upstream text in %q", string(body))
	}
	if !strings.Contains(string(body), codeUnavailable) {
		t.Fatalf("expected %q in %q", codeUnavailable, string(body))
	}
}
