package repo

import (
	"go-backend/internal/store/model"
	"gorm.io/gorm"
)

func (r *Repository) RoutingProfiles() ([]model.RoutingProfile, error) {
	var rows []model.RoutingProfile
	err := r.db.Order("id ASC").Find(&rows).Error
	return rows, err
}

func (r *Repository) RoutingProfile(id int64) (*model.RoutingProfile, error) {
	var row model.RoutingProfile
	err := r.db.Where("id = ?", id).Take(&row).Error
	return &row, err
}

func (r *Repository) SaveRoutingProfile(row *model.RoutingProfile) error {
	return r.db.Save(row).Error
}

func (r *Repository) DeleteRoutingProfile(id int64) error {
	return r.db.Where("id = ?", id).Delete(&model.RoutingProfile{}).Error
}

func (r *Repository) RuleLibraries() ([]model.RuleLibrary, error) {
	var rows []model.RuleLibrary
	err := r.db.Omit("Content").Order("id ASC").Find(&rows).Error
	return rows, err
}

func (r *Repository) RuleLibrary(id int64) (*model.RuleLibrary, error) {
	var row model.RuleLibrary
	err := r.db.Where("id = ?", id).Take(&row).Error
	return &row, err
}

func (r *Repository) SaveRuleLibrary(row *model.RuleLibrary) error {
	return r.db.Save(row).Error
}

// A scheduled refresh can finish after an edit or deletion. Only replace
// the same revision we fetched. Never resurrect a row or lose good data.
func (r *Repository) RefreshRuleLibrary(row *model.RuleLibrary, previousFetch int64) error {
	fields := []string{"LastFetch", "LastError"}
	if row.LastError == "" {
		fields = append(fields, "UpdatedTime", "Count", "Content")
	}
	result := r.db.Model(&model.RuleLibrary{}).Where("id = ? AND url = ? AND format = ? AND last_fetch = ?", row.ID, row.URL, row.Format, previousFetch).Select(fields).Updates(row)
	if result.Error == nil && result.RowsAffected == 0 {
		return gorm.ErrRecordNotFound
	}
	return result.Error
}

func (r *Repository) DeleteRuleLibrary(id int64) error {
	return r.db.Where("id = ?", id).Delete(&model.RuleLibrary{}).Error
}
