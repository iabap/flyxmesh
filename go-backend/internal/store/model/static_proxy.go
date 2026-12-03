package model

const (
	StaticProxyProtocolSOCKS5 = "socks5"
	StaticProxyProtocolHTTP   = "http"

	StaticProxyStatusUnknown = "unknown"
	StaticProxyStatusOnline  = "online"
	StaticProxyStatusOffline = "offline"

	StaticProxySourceNode   = "node"
	StaticProxySourceTunnel = "tunnel"

	StaticProxySyncPending = "pending"
	StaticProxySyncApplied = "applied"
	StaticProxySyncFailed  = "failed"
)

// StaticProxy stores an upstream third-party static residential / ISP proxy.
type StaticProxy struct {
	ID                 int64  `gorm:"primaryKey;autoIncrement"`
	Name               string `gorm:"type:varchar(100);not null"`
	Protocol           string `gorm:"type:varchar(8);not null"`
	Host               string `gorm:"type:varchar(255);not null"`
	Port               int    `gorm:"not null"`
	Username           string `gorm:"type:varchar(255);not null;default:''"`
	PasswordCiphertext string `gorm:"column:password_ciphertext;type:text;not null;default:''"`
	UDPEnabled         bool   `gorm:"column:udp_enabled;not null;default:false"`
	CountryCode        string `gorm:"column:country_code;type:varchar(8);not null;default:''"`
	Region             string `gorm:"type:varchar(100);not null;default:''"`
	Tags               string `gorm:"type:text;not null;default:'[]'"`
	ExitIP             string `gorm:"column:exit_ip;type:varchar(45);not null;default:''"`
	LatencyMs          *int64 `gorm:"column:latency_ms"`
	Status             string `gorm:"type:varchar(12);not null;default:'unknown';index:idx_static_proxy_status"`
	ProbeReason        string `gorm:"column:probe_reason;type:varchar(64);not null;default:''"`
	LastCheckedAt      *int64 `gorm:"column:last_checked_at"`
	ExpiresAt          *int64 `gorm:"column:expires_at;index:idx_static_proxy_enabled_exp,priority:2"`
	Remark             string `gorm:"type:text;not null;default:''"`
	Enabled            bool   `gorm:"not null;index:idx_static_proxy_enabled_exp,priority:1"`
	Revision           int64  `gorm:"not null;default:1"`
	CreatedAt          int64  `gorm:"column:created_at;not null"`
	UpdatedAt          int64  `gorm:"column:updated_at;not null"`
}

func (StaticProxy) TableName() string { return "static_proxies" }

// StaticProxyBinding binds a node inbound or relay tunnel line to a StaticProxy
// via an isolated per-binding credential and server-side routing rule.
type StaticProxyBinding struct {
	ID                   int64   `gorm:"primaryKey;autoIncrement"`
	Name                 string  `gorm:"type:varchar(100);not null"`
	StaticProxyID        int64   `gorm:"column:static_proxy_id;not null;index:idx_spb_proxy"`
	SourceType           string  `gorm:"column:source_type;type:varchar(8);not null;index:idx_spb_source,priority:1"`
	SourceID             int64   `gorm:"column:source_id;not null;index:idx_spb_source,priority:2"`
	SourceRelayID        *int64  `gorm:"column:source_relay_id;index:idx_spb_source,priority:3"`
	TargetNodeID         int64   `gorm:"column:target_node_id;not null;index:idx_spb_target_node"`
	TargetKernelID       int64   `gorm:"column:target_kernel_id;not null;index:idx_spb_kernel_enabled,priority:1"`
	TargetInboundID      int64   `gorm:"column:target_inbound_id;not null;index:idx_spb_inbound"`
	CredentialID         string  `gorm:"column:credential_id;type:varchar(36);not null;uniqueIndex"`
	CredentialCiphertext string  `gorm:"column:credential_ciphertext;type:text;not null;default:''"`
	RouteUser            string  `gorm:"column:route_user;type:varchar(64);not null;uniqueIndex"`
	ExportTokenHash      *string `gorm:"column:export_token_hash;type:varchar(64);uniqueIndex"`
	Enabled              bool    `gorm:"not null;index:idx_spb_kernel_enabled,priority:2"`
	ConfigRevision       int64   `gorm:"not null;default:1"`
	SortOrder            int     `gorm:"column:sort_order;not null;default:0"`
	CreatedAt            int64   `gorm:"column:created_at;not null"`
	UpdatedAt            int64   `gorm:"column:updated_at;not null"`
}

func (StaticProxyBinding) TableName() string { return "static_proxy_bindings" }

// StaticProxyBindingGroup links a StaticProxyBinding into an existing NodeGroup.
type StaticProxyBindingGroup struct {
	BindingID   int64 `gorm:"column:binding_id;primaryKey;autoIncrement:false"`
	NodeGroupID int64 `gorm:"column:node_group_id;primaryKey;autoIncrement:false;index:idx_spbg_group_binding,priority:1"`
	CreatedAt   int64 `gorm:"column:created_at;not null"`
}

func (StaticProxyBindingGroup) TableName() string { return "static_proxy_binding_groups" }

// StaticProxyKernelSync tracks desired vs applied kernel revisions for bindings.
type StaticProxyKernelSync struct {
	KernelID             int64  `gorm:"column:kernel_id;primaryKey;autoIncrement:false"`
	NodeID               int64  `gorm:"column:node_id;not null;index"`
	DesiredRevision      int64  `gorm:"column:desired_revision;not null;default:0"`
	AppliedRevision      int64  `gorm:"column:applied_revision;not null;default:0"`
	AppliedSnapshotKnown bool   `gorm:"not null;default:false"`
	AppliedExpiresAt     *int64 `gorm:"index"`
	AppliedHash          string `gorm:"column:applied_hash;type:varchar(64);not null;default:''"`
	Status               string `gorm:"type:varchar(16);not null;default:'pending';index:idx_spks_status_retry,priority:1"`
	ErrorCode            string `gorm:"column:error_code;type:varchar(64);not null;default:''"`
	ErrorMessage         string `gorm:"column:error_message;type:text;not null;default:''"`
	AttemptCount         int    `gorm:"column:attempt_count;not null;default:0"`
	NextRetryAt          *int64 `gorm:"column:next_retry_at;index:idx_spks_status_retry,priority:2"`
	UpdatedAt            int64  `gorm:"column:updated_at;not null"`
}

func (StaticProxyKernelSync) TableName() string { return "static_proxy_kernel_sync" }
