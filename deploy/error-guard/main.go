package main

import (
	"bytes"
	"compress/gzip"
	"context"
	"encoding/json"
	"errors"
	"fmt"
	"io"
	"log"
	"net/http"
	"net/http/httputil"
	"net/url"
	"os"
	"os/signal"
	"regexp"
	"strconv"
	"strings"
	"syscall"
	"time"
)

const (
	defaultListenAddr = ":3001"
	defaultUpstream   = "http://new-api:3000"
	maxErrorBodyBytes = 64 * 1024

	msgUnavailable = "XYGate 当前上游线路维护中，请稍后重试或联系客服"
	msgRateLimited = "XYGate 当前请求繁忙，请稍后重试"
	msgUpstreamErr = "XYGate 服务暂时异常，请稍后重试"

	codeUnavailable = "xygate_upstream_unavailable"
	codeRateLimited = "xygate_rate_limited"
	codeUpstreamErr = "xygate_upstream_error"
)

var (
	requestIDPattern = regexp.MustCompile(`\(request id:\s*([^)]+)\)`)
	urlPattern       = regexp.MustCompile(`https?://[^\s"'<>)]+`)

	upstreamOrChannelCodes = map[string]struct{}{
		"bad_response_status_code":  {},
		"do_request_failed":         {},
		"bad_response":              {},
		"bad_response_body":         {},
		"empty_response":            {},
		"read_response_body_failed": {},
		"get_channel_failed":        {},
	}

	safeClient400Codes = map[string]struct{}{
		"context_length_exceeded":    {},
		"string_above_max_length":    {},
		"invalid_value":              {},
		"missing_required_parameter": {},
		"unsupported_parameter":      {},
		"model_not_found":            {},
	}

	upstreamBillingOrAuthCodes = map[string]struct{}{
		"insufficient_balance":            {},
		"enterprise_insufficient_balance": {},
		"insufficient_quota":              {},
		"billing_hard_limit_reached":      {},
		"invalid_api_key":                 {},
		"authentication_error":            {},
		"permission_error":                {},
	}

	upstreamBillingOrAuthTypes = map[string]struct{}{
		"insufficient_balance": {},
		"insufficient_quota":   {},
		"billing_error":        {},
		"authentication_error": {},
		"permission_error":     {},
	}

	rateLimitCodes = map[string]struct{}{
		"rate_limit_exceeded": {},
		"overloaded_error":    {},
		"too_many_requests":   {},
	}

	rateLimitTypes = map[string]struct{}{
		"rate_limit_error": {},
		"overloaded_error": {},
	}

	upstreamLeakMarkers = []string{
		"余额不足",
		"钱包",
		"充值",
		"credit",
		"billing",
		"api key",
		"api_key",
		"apikey",
		"teamorouter",
		"insufficient_balance",
		"insufficient balance",
	}

	client400ForbiddenKeywords = []string{
		"余额",
		"钱包",
		"充值",
		"credit",
		"billing",
		"balance",
		"quota",
		"wallet",
		"recharge",
		"api key",
		"api_key",
		"apikey",
		"key",
		"teamorouter",
	}
)

type errorEnvelope struct {
	Error *errorDetail `json:"error"`
}

type errorDetail struct {
	Message string `json:"message"`
	Type    string `json:"type"`
	Param   string `json:"param"`
	Code    any    `json:"code"`
}

func errorCodeString(code any) string {
	switch v := code.(type) {
	case string:
		return strings.TrimSpace(v)
	case json.Number:
		return strings.TrimSpace(v.String())
	case float64:
		return strconv.FormatFloat(v, 'f', -1, 64)
	default:
		return ""
	}
}

func extractRequestID(text string) string {
	matches := requestIDPattern.FindStringSubmatch(text)
	if len(matches) < 2 {
		return ""
	}
	return strings.TrimSpace(matches[1])
}

func containsThirdPartyURL(text string) bool {
	matches := urlPattern.FindAllString(text, -1)
	for _, raw := range matches {
		cleaned := strings.TrimRight(raw, ".,;:!?")
		parsed, err := url.Parse(cleaned)
		if err != nil {
			return true
		}
		host := strings.ToLower(parsed.Hostname())
		if host == "" {
			continue
		}
		if host == "xygate.xyz" || strings.HasSuffix(host, ".xygate.xyz") {
			continue
		}
		return true
	}
	return false
}

func containsAny(haystack string, needles []string) bool {
	for _, needle := range needles {
		if strings.Contains(haystack, needle) {
			return true
		}
	}
	return false
}

func isUpstreamOrChannelCode(codeLower string) bool {
	if strings.HasPrefix(codeLower, "channel:") {
		return true
	}
	_, ok := upstreamOrChannelCodes[codeLower]
	return ok
}

func buildErrorBody(code, message, requestID string) []byte {
	fullMessage := message
	if requestID != "" {
		fullMessage = fmt.Sprintf("%s (request id: %s)", message, requestID)
	}
	payload := errorEnvelope{
		Error: &errorDetail{
			Message: fullMessage,
			Type:    "xygate_error",
			Param:   "",
			Code:    code,
		},
	}
	data, _ := json.Marshal(payload)
	return data
}

func sanitizeErrorResponse(statusCode int, body []byte) (int, []byte, bool) {
	if statusCode < 400 {
		return statusCode, body, false
	}

	var env errorEnvelope
	hasJSONError := json.Unmarshal(body, &env) == nil && env.Error != nil

	rawText := string(body)
	var errMsg, errTypeLower, codeLower string
	var requestID string
	if hasJSONError {
		errMsg = env.Error.Message
		errTypeLower = strings.ToLower(strings.TrimSpace(env.Error.Type))
		codeLower = strings.ToLower(errorCodeString(env.Error.Code))
		requestID = extractRequestID(errMsg)
	}
	if requestID == "" {
		requestID = extractRequestID(rawText)
	}

	msgLower := strings.ToLower(errMsg)
	rawLower := strings.ToLower(rawText)
	hasThirdPartyURL := containsThirdPartyURL(errMsg) || containsThirdPartyURL(rawText)

	if hasJSONError && errTypeLower == "new_api_error" {
		if !isUpstreamOrChannelCode(codeLower) && !hasThirdPartyURL && !containsAny(msgLower, upstreamLeakMarkers) {
			return statusCode, body, false
		}
	}

	if hasJSONError && statusCode == http.StatusBadRequest {
		if _, ok := safeClient400Codes[codeLower]; ok && !hasThirdPartyURL && !containsAny(msgLower, client400ForbiddenKeywords) {
			return statusCode, body, false
		}
	}

	if _, ok := upstreamBillingOrAuthCodes[codeLower]; ok {
		return http.StatusServiceUnavailable, buildErrorBody(codeUnavailable, msgUnavailable, requestID), true
	}
	if _, ok := upstreamBillingOrAuthTypes[errTypeLower]; ok {
		return http.StatusServiceUnavailable, buildErrorBody(codeUnavailable, msgUnavailable, requestID), true
	}
	if containsAny(msgLower, upstreamLeakMarkers) || containsAny(rawLower, upstreamLeakMarkers) {
		return http.StatusServiceUnavailable, buildErrorBody(codeUnavailable, msgUnavailable, requestID), true
	}
	if statusCode == http.StatusUnauthorized || statusCode == http.StatusForbidden {
		return http.StatusServiceUnavailable, buildErrorBody(codeUnavailable, msgUnavailable, requestID), true
	}

	if statusCode == http.StatusTooManyRequests {
		return http.StatusTooManyRequests, buildErrorBody(codeRateLimited, msgRateLimited, requestID), true
	}
	if _, ok := rateLimitCodes[codeLower]; ok {
		return http.StatusTooManyRequests, buildErrorBody(codeRateLimited, msgRateLimited, requestID), true
	}
	if _, ok := rateLimitTypes[errTypeLower]; ok {
		return http.StatusTooManyRequests, buildErrorBody(codeRateLimited, msgRateLimited, requestID), true
	}

	newStatus := http.StatusBadGateway
	if statusCode == http.StatusServiceUnavailable || statusCode == http.StatusGatewayTimeout {
		newStatus = statusCode
	}
	return newStatus, buildErrorBody(codeUpstreamErr, msgUpstreamErr, requestID), true
}

func decodeBodyForInspection(contentEncoding string, raw []byte) ([]byte, bool) {
	if !strings.EqualFold(strings.TrimSpace(contentEncoding), "gzip") {
		return raw, true
	}
	gz, err := gzip.NewReader(bytes.NewReader(raw))
	if err != nil {
		return nil, false
	}
	defer gz.Close()
	decoded, err := io.ReadAll(io.LimitReader(gz, maxErrorBodyBytes+1))
	if err != nil || len(decoded) > maxErrorBodyBytes {
		return nil, false
	}
	return decoded, true
}

func newProxy(target *url.URL) *httputil.ReverseProxy {
	proxy := httputil.NewSingleHostReverseProxy(target)
	proxy.FlushInterval = -1

	proxy.ModifyResponse = func(resp *http.Response) error {
		if resp.StatusCode < 400 {
			return nil
		}

		origBody := resp.Body
		raw, err := io.ReadAll(io.LimitReader(origBody, maxErrorBodyBytes+1))
		if err != nil {
			_ = origBody.Close()
			newBody := buildErrorBody(codeUpstreamErr, msgUpstreamErr, "")
			applyRewrittenResponse(resp, http.StatusBadGateway, newBody)
			return nil
		}

		if len(raw) > maxErrorBodyBytes {
			// Body exceeded inspection limit; rewrite error responses rather than risking leaking upstream content.
			_ = origBody.Close()
			newStatus := http.StatusBadGateway
			if resp.StatusCode == http.StatusTooManyRequests {
				newStatus = http.StatusTooManyRequests
				applyRewrittenResponse(resp, newStatus, buildErrorBody(codeRateLimited, msgRateLimited, ""))
				return nil
			}
			if resp.StatusCode == http.StatusServiceUnavailable || resp.StatusCode == http.StatusGatewayTimeout {
				newStatus = resp.StatusCode
			}
			applyRewrittenResponse(resp, newStatus, buildErrorBody(codeUpstreamErr, msgUpstreamErr, ""))
			return nil
		}

		inspectBytes, ok := decodeBodyForInspection(resp.Header.Get("Content-Encoding"), raw)
		if !ok {
			_ = origBody.Close()
			newStatus := http.StatusBadGateway
			if resp.StatusCode == http.StatusServiceUnavailable || resp.StatusCode == http.StatusGatewayTimeout {
				newStatus = resp.StatusCode
			}
			applyRewrittenResponse(resp, newStatus, buildErrorBody(codeUpstreamErr, msgUpstreamErr, ""))
			return nil
		}

		newStatus, newBody, rewritten := sanitizeErrorResponse(resp.StatusCode, inspectBytes)
		if !rewritten {
			resp.Body = io.NopCloser(io.MultiReader(bytes.NewReader(raw), origBody))
			return nil
		}

		_ = origBody.Close()
		applyRewrittenResponse(resp, newStatus, newBody)
		return nil
	}

	proxy.ErrorHandler = func(w http.ResponseWriter, r *http.Request, err error) {
		if errors.Is(err, context.Canceled) {
			return
		}
		log.Printf("upstream proxy error for %s %s: %v", r.Method, r.URL.Path, err)
		body := buildErrorBody(codeUpstreamErr, msgUpstreamErr, "")
		w.Header().Set("Content-Type", "application/json; charset=utf-8")
		w.Header().Set("Content-Length", strconv.Itoa(len(body)))
		w.WriteHeader(http.StatusBadGateway)
		_, _ = w.Write(body)
	}

	return proxy
}

func applyRewrittenResponse(resp *http.Response, statusCode int, body []byte) {
	resp.StatusCode = statusCode
	resp.Status = fmt.Sprintf("%d %s", statusCode, http.StatusText(statusCode))
	resp.Body = io.NopCloser(bytes.NewReader(body))
	resp.ContentLength = int64(len(body))
	resp.Header.Del("Content-Encoding")
	resp.Header.Del("Transfer-Encoding")
	resp.Header.Set("Content-Type", "application/json; charset=utf-8")
	resp.Header.Set("Content-Length", strconv.Itoa(len(body)))
}

func envOrDefault(key, fallback string) string {
	val := strings.TrimSpace(os.Getenv(key))
	if val == "" {
		return fallback
	}
	return val
}

func main() {
	listenAddr := envOrDefault("LISTEN_ADDR", defaultListenAddr)
	upstreamRaw := envOrDefault("UPSTREAM_URL", defaultUpstream)

	target, err := url.Parse(upstreamRaw)
	if err != nil || target.Scheme == "" || target.Host == "" {
		log.Fatalf("invalid UPSTREAM_URL %q: %v", upstreamRaw, err)
	}

	proxy := newProxy(target)
	mux := http.NewServeMux()
	mux.HandleFunc("/healthz", func(w http.ResponseWriter, _ *http.Request) {
		w.WriteHeader(http.StatusOK)
		_, _ = w.Write([]byte("ok"))
	})
	mux.Handle("/", proxy)

	srv := &http.Server{
		Addr:              listenAddr,
		Handler:           mux,
		ReadHeaderTimeout: 10 * time.Second,
	}

	ctx, stop := signal.NotifyContext(context.Background(), syscall.SIGINT, syscall.SIGTERM)
	defer stop()

	go func() {
		log.Printf("xygate-error-guard listening on %s -> %s", listenAddr, target.String())
		if err := srv.ListenAndServe(); err != nil && !errors.Is(err, http.ErrServerClosed) {
			log.Fatalf("server failed: %v", err)
		}
	}()

	<-ctx.Done()
	shutdownCtx, cancel := context.WithTimeout(context.Background(), 10*time.Second)
	defer cancel()
	_ = srv.Shutdown(shutdownCtx)
}
