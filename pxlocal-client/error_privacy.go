package main

import (
	"regexp"
	"strings"
	"unicode/utf8"
)

// Library errors can carry the complete request, including URL credentials,
// a signed path, a share link, or echoed headers. Keep the diagnostic text
// around those values. Do not run this over configuration inputs or backups.
var (
	errorHeader = regexp.MustCompile(`(?i)\b((?:proxy-)?authorization|(?:set-)?cookie)\s*:\s*[^\r\n]+`)
	errorURL    = regexp.MustCompile(`(?i)\b[a-z][a-z0-9+.-]*://[^\s<>"]+`)
	errorSecret = regexp.MustCompile(`(?i)(["']?(?:user[_-]?name|user|login|password|passwd|token|secret|access[_-]?token|refresh[_-]?token|api[_-]?key|access[_-]?key|private[_-]?key|uuid|cookie|authorization|用户名|账号|密码|密钥|令牌)["']?\s*[:=：]\s*)(?:"(?:\\.|[^"\\\r\n])*"?|'(?:\\.|[^'\\\r\n])*'?|(?:basic|bearer)\s+\S+|[^\s,;}&]+)`)
	errorAuth   = regexp.MustCompile(`(?i)\b(basic|bearer)\s+[a-z0-9._~+/=-]+`)
	errorUUID   = regexp.MustCompile(`(?i)\b[0-9a-f]{8}-(?:[0-9a-f]{4}-){3}[0-9a-f]{12}\b`)
)

func redactDetail(text string) string {
	if text == "" {
		return ""
	}
	const limit = 8192
	if len(text) > limit {
		n := limit
		for n > 0 && !utf8.RuneStart(text[n]) {
			n--
		}
		text = text[:n] + "…"
	}
	if strings.Contains(text, ":") {
		text = errorHeader.ReplaceAllString(text, "$1: [已隐藏]")
	}
	if strings.Contains(text, "://") {
		text = errorURL.ReplaceAllString(text, "[链接已隐藏]")
	}
	if strings.ContainsAny(text, ":=：") {
		text = errorSecret.ReplaceAllString(text, "$1[已隐藏]")
	}
	if strings.ContainsAny(text, " \n\r\t") {
		text = errorAuth.ReplaceAllString(text, "$1 [已隐藏]")
	}
	if len(text) >= 36 && strings.Contains(text, "-") {
		text = errorUUID.ReplaceAllString(text, "[标识已隐藏]")
	}
	return text
}

func displayError(err error) string {
	return redactDetail(err.Error())
}
