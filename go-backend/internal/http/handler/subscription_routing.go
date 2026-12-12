package handler

import (
	"crypto/sha256"
	"encoding/hex"
	"net/http"

	"go-backend/internal/http/response"
	"go-backend/internal/kernel"
)

// Each private subscription gets a stable, separate local controller
// password. Neither the panel JWT nor the original URL token is exported.
func routingControllerSecret(token string) string {
	sum := sha256.Sum256([]byte("flyxmesh/clash-controller/v1/" + token))
	return hex.EncodeToString(sum[:16])
}

// The built-in rules are independent of node credentials and templates. This
// preview also works before a new subscription has any node groups.
func (h *Handler) subscriptionRoutingPreview(w http.ResponseWriter, r *http.Request) {
	var req struct {
		Routing     kernel.SubscriptionRouting `json:"routing"`
		ProfileID   int64                      `json:"profileId,omitempty"`
		Destination string                     `json:"destination"`
	}
	if r.Method != http.MethodPost || decodeJSON(r.Body, &req) != nil {
		response.WriteJSON(w, response.ErrDefault("请求参数错误"))
		return
	}
	p := subPipeline{Rules: true, Routing: &req.Routing, RoutingProfileID: req.ProfileID}
	routing, err := h.resolveRouting(p)
	if err != nil {
		response.WriteJSON(w, response.ErrDefault(err.Error()))
		return
	}
	result, err := routing.Preview(req.Destination)
	if err != nil {
		response.WriteJSON(w, response.ErrDefault(err.Error()))
		return
	}
	response.WriteJSON(w, response.OK(result))
}
