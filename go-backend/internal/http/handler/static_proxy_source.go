package handler

import (
	"fmt"
	"net/http"
	"strings"

	"go-backend/internal/http/response"
	"go-backend/internal/static_proxy"
	"go-backend/internal/store/model"
	"go-backend/internal/store/repo"
)

type staticProxyNodeSourceView struct {
	SourceType   string `json:"sourceType"` // "node"
	SourceID     int64  `json:"sourceId"`   // inboundId
	NodeID       int64  `json:"nodeId"`
	NodeName     string `json:"nodeName"`
	NodeOnline   bool   `json:"nodeOnline"`
	KernelID     int64  `json:"kernelId"`
	KernelType   string `json:"kernelType"`
	KernelStatus string `json:"kernelStatus"`
	InboundID    int64  `json:"inboundId"`
	InboundName  string `json:"inboundName"`
	Protocol     string `json:"protocol"`
	ShareAddress string `json:"shareAddress"`
	SharePort    int    `json:"sharePort"`
	Enabled      bool   `json:"enabled"`
	Compatible   bool   `json:"compatible"`
	Reason       string `json:"reason,omitempty"`
}

type staticProxyTunnelSourceView struct {
	SourceType        string              `json:"sourceType"` // "tunnel"
	SourceID          int64               `json:"sourceId"`   // tunnelId
	SourceRelayID     int64               `json:"sourceRelayId"`
	TunnelName        string              `json:"tunnelName"`
	RelayName         string              `json:"relayName"`
	ForwardID         int64               `json:"forwardId"`
	ForwardStatus     int                 `json:"forwardStatus"`
	ShareHost         string              `json:"shareHost"`
	Entries           []repo.ForwardEntry `json:"entries"`
	TargetNodeID      int64               `json:"targetNodeId"`
	TargetNodeName    string              `json:"targetNodeName"`
	TargetNodeOnline  bool                `json:"targetNodeOnline"`
	TargetKernelID    int64               `json:"targetKernelId"`
	TargetKernelType  string              `json:"targetKernelType"`
	TargetInboundID   int64               `json:"targetInboundId"`
	TargetInboundName string              `json:"targetInboundName"`
	TargetProtocol    string              `json:"targetProtocol"`
	Compatible        bool                `json:"compatible"`
	Reason            string              `json:"reason,omitempty"`
}

type resolvedBindingTarget struct {
	SourceType      string
	SourceID        int64
	SourceRelayID   *int64
	TargetNodeID    int64
	TargetKernelID  int64
	TargetInboundID int64
	DefaultName     string
}

func (h *Handler) staticProxyBindingSources(w http.ResponseWriter, r *http.Request) {
	if r.Method != http.MethodPost {
		response.WriteJSON(w, response.ErrDefault("请求失败"))
		return
	}
	rows, err := h.repo.ListNodeInbounds()
	if err != nil {
		response.WriteJSON(w, response.Err(-2, err.Error()))
		return
	}
	kernels, err := h.repo.ListNodeKernels(0)
	if err != nil {
		response.WriteJSON(w, response.Err(-2, err.Error()))
		return
	}
	kernelMap := make(map[int64]model.NodeKernel, len(kernels))
	for _, k := range kernels {
		kernelMap[k.ID] = k
	}
	nodes, _ := h.repo.ListAllNodes()
	nodeMap := make(map[int64]model.Node, len(nodes))
	for _, n := range nodes {
		nodeMap[n.ID] = n
	}

	inboundMap := make(map[int64]model.NodeInbound, len(rows))
	var nodeSources []staticProxyNodeSourceView
	for _, row := range rows {
		inboundMap[row.ID] = row
		if isExternalInbound(&row) {
			continue
		}
		k := kernelMap[row.KernelID]
		n := nodeMap[row.NodeID]
		item := staticProxyNodeSourceView{
			SourceType:   model.StaticProxySourceNode,
			SourceID:     row.ID,
			NodeID:       row.NodeID,
			NodeName:     n.Name,
			NodeOnline:   n.Status == 1,
			KernelID:     row.KernelID,
			KernelType:   k.KernelType,
			KernelStatus: kernelStatusOnNode(k.Status, &n),
			InboundID:    row.ID,
			InboundName:  row.Name,
			Protocol:     row.Protocol,
			ShareAddress: inboundShareAddress(&row, &n),
			SharePort:    effectiveSharePort(&row),
			Enabled:      row.Enabled == 1,
			Compatible:   true,
		}
		if err := static_proxy.ValidateTargetCompatibility(k, row); err != nil {
			item.Compatible = false
			item.Reason = err.Error()
		} else if row.RelayOnly == 1 || (isLoopbackListen(row.Listen) && row.SharePort == 0) {
			item.Compatible = false
			item.Reason = "该入站仅限中转使用，请选择对应的中转隧道线路"
		} else if item.ShareAddress == "" {
			item.Compatible = false
			item.Reason = "服务器未配置可用的分享地址"
		}
		nodeSources = append(nodeSources, item)
	}
	if nodeSources == nil {
		nodeSources = []staticProxyNodeSourceView{}
	}

	relays, err := h.relayViews(0)
	if err != nil {
		response.WriteJSON(w, response.Err(-2, err.Error()))
		return
	}
	var tunnelSources []staticProxyTunnelSourceView
	for _, rel := range relays {
		row, ok := inboundMap[rel.InboundID]
		if !ok || isExternalInbound(&row) {
			continue
		}
		k := kernelMap[row.KernelID]
		n := nodeMap[row.NodeID]
		item := staticProxyTunnelSourceView{
			SourceType:        model.StaticProxySourceTunnel,
			SourceID:          rel.TunnelID,
			SourceRelayID:     rel.ID,
			TunnelName:        rel.TunnelName,
			RelayName:         rel.Name,
			ForwardID:         rel.ForwardID,
			ForwardStatus:     rel.ForwardStatus,
			ShareHost:         rel.ShareHost,
			Entries:           rel.Entries,
			TargetNodeID:      row.NodeID,
			TargetNodeName:    n.Name,
			TargetNodeOnline:  n.Status == 1,
			TargetKernelID:    row.KernelID,
			TargetKernelType:  k.KernelType,
			TargetInboundID:   row.ID,
			TargetInboundName: row.Name,
			TargetProtocol:    row.Protocol,
			Compatible:        true,
		}
		if err := static_proxy.ValidateTargetCompatibility(k, row); err != nil {
			item.Compatible = false
			item.Reason = err.Error()
		} else if !rel.ForwardExists || rel.ForwardStatus != 1 {
			item.Compatible = false
			item.Reason = "中转转发已暂停或已删除"
		} else if len(rel.Entries) == 0 {
			item.Compatible = false
			item.Reason = "中转隧道没有可用入口端口"
		}
		tunnelSources = append(tunnelSources, item)
	}
	if tunnelSources == nil {
		tunnelSources = []staticProxyTunnelSourceView{}
	}

	tunnels, _ := h.repo.ListAllTunnels()
	tunnelList := make([]map[string]interface{}, 0, len(tunnels))
	relayCountByTunnel := make(map[int64]int)
	for _, ts := range tunnelSources {
		relayCountByTunnel[ts.SourceID]++
	}
	for _, t := range tunnels {
		tunnelList = append(tunnelList, map[string]interface{}{
			"id":         t.ID,
			"name":       t.Name,
			"status":     t.Status,
			"relayCount": relayCountByTunnel[t.ID],
		})
	}

	groups, _ := h.repo.ListNodeGroups()
	groupList := make([]map[string]interface{}, 0, len(groups))
	for _, g := range groups {
		groupList = append(groupList, map[string]interface{}{
			"id":   g.ID,
			"name": g.Name,
		})
	}

	response.WriteJSON(w, response.OK(map[string]interface{}{
		"nodes":      nodeSources,
		"tunnels":    tunnelSources,
		"rawTunnels": tunnelList,
		"nodeGroups": groupList,
	}))
}

func (h *Handler) resolveBindingTarget(sourceType string, sourceID int64, sourceRelayID *int64) (*resolvedBindingTarget, error) {
	sourceType = strings.ToLower(strings.TrimSpace(sourceType))
	switch sourceType {
	case model.StaticProxySourceNode:
		if sourceID <= 0 {
			return nil, errText("请选择服务器入站")
		}
		row, err := h.repo.GetNodeInbound(sourceID)
		if err != nil || row == nil {
			return nil, errText("目标入站不存在")
		}
		k, err := h.repo.GetNodeKernel(row.KernelID)
		if err != nil || k == nil {
			return nil, errText("目标内核不存在")
		}
		if err := static_proxy.ValidateTargetCompatibility(*k, *row); err != nil {
			return nil, errText(err.Error())
		}
		if row.RelayOnly == 1 || (isLoopbackListen(row.Listen) && row.SharePort == 0) {
			return nil, errText("该入站仅限中转使用，请选择对应的中转隧道线路")
		}
		node, _ := h.repo.GetNodeByID(row.NodeID)
		if inboundShareAddress(row, node) == "" {
			return nil, errText("目标服务器没有可用的分享地址")
		}
		nodeLabel := row.Name
		if node != nil && node.Name != "" {
			nodeLabel = fmt.Sprintf("%s · %s", node.Name, row.Name)
		}
		return &resolvedBindingTarget{
			SourceType:      model.StaticProxySourceNode,
			SourceID:        row.ID,
			SourceRelayID:   nil,
			TargetNodeID:    row.NodeID,
			TargetKernelID:  row.KernelID,
			TargetInboundID: row.ID,
			DefaultName:     nodeLabel,
		}, nil

	case model.StaticProxySourceTunnel:
		relays, err := h.relayViews(0)
		if err != nil {
			return nil, err
		}
		var chosen *relayView
		if sourceRelayID != nil && *sourceRelayID > 0 {
			for i := range relays {
				if relays[i].ID == *sourceRelayID {
					if sourceID > 0 && relays[i].TunnelID != sourceID {
						return nil, errText("中转线路与所选隧道不匹配")
					}
					chosen = &relays[i]
					break
				}
			}
			if chosen == nil {
				return nil, errText("中转线路不存在")
			}
		} else {
			if sourceID <= 0 {
				return nil, errText("请选择中转隧道或中转线路")
			}
			var matches []relayView
			for _, rel := range relays {
				if rel.TunnelID == sourceID {
					matches = append(matches, rel)
				}
			}
			if len(matches) == 0 {
				return nil, errText("该中转隧道尚无关联的中转线路，请先在「中转」页面为落地节点添加中转线路")
			}
			if len(matches) > 1 {
				return nil, errText("该隧道对应多条落地线路，请指定具体的中转线路")
			}
			chosen = &matches[0]
		}

		row, err := h.repo.GetNodeInbound(chosen.InboundID)
		if err != nil || row == nil {
			return nil, errText("中转指向的落地入站不存在")
		}
		k, err := h.repo.GetNodeKernel(row.KernelID)
		if err != nil || k == nil {
			return nil, errText("落地内核不存在")
		}
		if err := static_proxy.ValidateTargetCompatibility(*k, *row); err != nil {
			return nil, errText(err.Error())
		}
		if !chosen.ForwardExists || chosen.ForwardStatus != 1 {
			return nil, errText("该中转线路对应的转发规则已暂停或已删除")
		}
		if len(chosen.Entries) == 0 {
			return nil, errText("该中转线路没有可用入口端口")
		}
		rid := chosen.ID
		return &resolvedBindingTarget{
			SourceType:      model.StaticProxySourceTunnel,
			SourceID:        chosen.TunnelID,
			SourceRelayID:   &rid,
			TargetNodeID:    row.NodeID,
			TargetKernelID:  row.KernelID,
			TargetInboundID: row.ID,
			DefaultName:     chosen.Name,
		}, nil

	default:
		return nil, errText("来源类型必须是 node 或 tunnel")
	}
}
