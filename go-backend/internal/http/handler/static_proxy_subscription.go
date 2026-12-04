package handler

import (
	"fmt"
	"net/http"
	"net/url"
	"strconv"
	"strings"
	"time"

	"go-backend/internal/kernel"
	"go-backend/internal/static_proxy"
)

// openStaticProxySubscription serves GET/HEAD /api/v1/open_api/static-proxy-sub/{token}.
// The 128-bit token is stored hashed (SHA-256) and verified without leaking any
// upstream static proxy address or credentials in the rendered output.
func (h *Handler) openStaticProxySubscription(w http.ResponseWriter, r *http.Request) {
	if r.Method != http.MethodGet && r.Method != http.MethodHead {
		http.Error(w, "method not allowed", http.StatusMethodNotAllowed)
		return
	}
	token := strings.Trim(strings.TrimPrefix(r.URL.Path, "/api/v1/open_api/static-proxy-sub/"), "/")
	if len(token) != 32 {
		http.NotFound(w, r)
		return
	}
	tokenHash := static_proxy.HashExportToken(token)
	b, err := h.repo.GetStaticProxyBindingByTokenHash(tokenHash)
	if err != nil || b == nil || b.ExportTokenHash == nil || !static_proxy.ConstantTimeEqual(tokenHash, *b.ExportTokenHash) {
		http.NotFound(w, r)
		return
	}

	format := strings.ToLower(strings.TrimSpace(r.URL.Query().Get("format")))
	if format == "" {
		format = kernel.FormatForUserAgent(r.UserAgent())
	}

	var notice string
	nowMs := time.Now().UnixMilli()
	proxy, err := h.repo.GetStaticProxy(b.StaticProxyID)
	if err != nil || proxy == nil {
		notice = "⚠️ 关联静态 IP 不存在，请联系管理员"
	} else if !b.Enabled {
		notice = "⚠️ 该静态 IP 组合已停用，请联系管理员"
	} else if !proxy.Enabled {
		notice = "⚠️ 静态 IP 节点已停用，请联系管理员"
	} else if static_proxy.IsProxyExpired(proxy, nowMs) {
		notice = "⚠️ 静态 IP 已到期，请联系管理员"
	}

	var endpoints []kernel.Endpoint
	if notice == "" {
		box, berr := h.staticProxySecretBox()
		if berr != nil {
			http.Error(w, "internal error", http.StatusInternalServerError)
			return
		}
		credPass, derr := box.Decrypt(b.CredentialCiphertext)
		if derr != nil {
			http.Error(w, "internal error", http.StatusInternalServerError)
			return
		}
		cred := kernel.StaticProxyCredential{
			UUID:      b.CredentialID,
			Password:  credPass,
			RouteUser: b.RouteUser,
		}
		var reason string
		endpoints, reason = h.staticProxyEndpointsForBinding(b, cred)
		if reason != "" {
			notice = "⚠️ " + reason
		}
	}

	const updateIntervalHours = 12
	w.Header().Set("Cache-Control", "no-store")
	w.Header().Set("Profile-Update-Interval", strconv.Itoa(updateIntervalHours))
	var expire int64
	if proxy != nil && proxy.ExpiresAt != nil {
		expire = *proxy.ExpiresAt / 1000
	}
	w.Header().Set("Subscription-Userinfo", fmt.Sprintf("upload=0; download=0; total=0; expire=%d", expire))
	if notice != "" && (format == kernel.FormatPxLocal || format == kernel.FormatClash && r.Header.Get("X-Flyxmesh-Subscription") == "1") {
		http.Error(w, notice, http.StatusForbidden)
		return
	}

	var body, contentType string
	if notice != "" {
		body, contentType, err = kernel.Subscription(format, nil, kernel.SubOptions{Notices: []string{notice}})
	} else {
		body, contentType, err = kernel.Subscription(format, endpoints, kernel.SubOptions{
			ProfileName:         h.staticProxyPublicName(b),
			PxLocalSubscription: &kernel.PxLocalSubscription{UpdateIntervalHours: updateIntervalHours, ExpireTime: expire},
			SingboxSnell:        kernel.SingboxClientHasSnell(r.UserAgent()),
		})
	}
	if err != nil {
		http.Error(w, err.Error(), http.StatusBadRequest)
		return
	}

	w.Header().Set("Content-Type", contentType)
	w.Header().Set("Content-Disposition", "attachment; filename*=UTF-8''"+url.PathEscape(h.staticProxyPublicName(b)))
	if r.Method == http.MethodHead {
		return
	}
	_, _ = w.Write([]byte(body))
}
