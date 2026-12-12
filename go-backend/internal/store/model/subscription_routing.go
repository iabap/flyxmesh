package model

// RoutingProfile holds the portable policy, never node credentials. Its ID
// and rule library IDs are stable across subscription backups.
type RoutingProfile struct {
	ID          int64  `gorm:"primaryKey;autoIncrement" json:"id"`
	Name        string `gorm:"type:varchar(100);not null;uniqueIndex" json:"name"`
	Config      string `gorm:"type:text;not null" json:"config"`
	CreatedTime int64  `gorm:"not null" json:"createdTime"`
	UpdatedTime int64  `gorm:"not null" json:"updatedTime"`
}

func (RoutingProfile) TableName() string { return "subscription_routing_profile" }

// RuleLibrary.Content is the last good normalized snapshot. The source URL
// (which may include credentials) is never passed to a subscription renderer.
type RuleLibrary struct {
	ID            int64  `gorm:"primaryKey;autoIncrement" json:"id"`
	Name          string `gorm:"type:varchar(100);not null;uniqueIndex" json:"name"`
	URL           string `gorm:"type:text;not null" json:"url"`
	Format        string `gorm:"type:varchar(24);not null" json:"format"`
	Content       string `gorm:"type:text;not null" json:"content,omitempty"`
	Count         int    `gorm:"not null" json:"count"`
	IntervalHours int    `gorm:"not null" json:"intervalHours"`
	LastFetch     int64  `gorm:"not null" json:"lastFetch"`
	LastError     string `gorm:"type:text;not null;default:''" json:"lastError"`
	CreatedTime   int64  `gorm:"not null" json:"createdTime"`
	UpdatedTime   int64  `gorm:"not null" json:"updatedTime"`
}

func (RuleLibrary) TableName() string { return "subscription_rule_library" }
