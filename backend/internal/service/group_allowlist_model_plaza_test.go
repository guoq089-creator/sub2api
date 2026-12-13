//go:build unit

package service

import (
	"context"
	"testing"

	"github.com/stretchr/testify/require"
)

func newAllowlistPlazaForTest(groups []Group) (*ModelPlazaService, *BillingService, *ModelPricingResolver) {
	input := 1e-6
	billing := newTestBillingServiceWithPrices(map[string]*ModelPricing{
		"claude-sonnet-4": {InputPricePerToken: input},
	})
	resolver := NewReferencePricingResolver(nil, billing)
	service := NewGroupAllowlistModelPlazaService(
		&stubGroupRepoForAvailable{activeGroups: groups},
		nil,
		billing,
		resolver,
		NewPricingQuoteService(billing, resolver),
	)
	return service, billing, resolver
}

func TestGroupAllowlistModelPlaza_AddRemoveAndRateChange(t *testing.T) {
	groups := []Group{{
		ID:                        7,
		Name:                      "GPT -Plus【特惠】",
		Platform:                  PlatformAnthropic,
		RateMultiplier:            0.25,
		LongContextPricingEnabled: true,
		ModelAllowlist: GroupModelAllowlist{
			Enabled: false,
			Models:  []string{"claude-sonnet-4"},
		},
	}}
	service, billing, resolver := newAllowlistPlazaForTest(groups)

	out, err := service.ListGroups(context.Background())
	require.NoError(t, err)
	require.Len(t, out, 1)
	require.Len(t, out[0].Models, 1)
	require.Equal(t, "claude-sonnet-4", out[0].Models[0].Name)

	quoted := service.ApplyViewerRates(out, nil)
	require.InDelta(t, 0.25e-6, *quoted[0].Models[0].Pricing.InputPrice, 1e-15)

	cost, err := billing.CalculateCostUnified(CostInput{
		Ctx:            context.Background(),
		Model:          "claude-sonnet-4",
		GroupID:        &groups[0].ID,
		Group:          &groups[0],
		Tokens:         UsageTokens{InputTokens: 1_000_000},
		RateMultiplier: groups[0].RateMultiplier,
		Resolver:       resolver,
	})
	require.NoError(t, err)
	require.InDelta(t, 0.25, cost.ActualCost, 1e-12)
	require.InDelta(t, cost.ActualCost, *quoted[0].Models[0].Pricing.InputPrice*1_000_000, 1e-12)

	// A rate edit changes the next backend quote without any channel update.
	groups[0].RateMultiplier = 0.5
	out, err = service.ListGroups(context.Background())
	require.NoError(t, err)
	quoted = service.ApplyViewerRates(out, nil)
	require.InDelta(t, 0.5e-6, *quoted[0].Models[0].Pricing.InputPrice, 1e-15)

	// Removing the configured model removes it from the public catalog.
	groups[0].ModelAllowlist.Models = nil
	out, err = service.ListGroups(context.Background())
	require.NoError(t, err)
	require.Empty(t, out)

	// Re-adding a priced model publishes it again.
	groups[0].ModelAllowlist.Models = []string{"claude-sonnet-4"}
	out, err = service.ListGroups(context.Background())
	require.NoError(t, err)
	require.Len(t, out, 1)
	require.Len(t, out[0].Models, 1)
}

func TestGroupAllowlistModelPlaza_OmitsModelsWithoutReferencePrice(t *testing.T) {
	groups := []Group{{
		ID:             8,
		Name:           "unpriced",
		Platform:       PlatformOpenAI,
		RateMultiplier: 1,
		ModelAllowlist: GroupModelAllowlist{
			Enabled: false,
			Models:  []string{"unknown-model-xyz"},
		},
	}}
	service, _, _ := newAllowlistPlazaForTest(groups)

	out, err := service.ListGroups(context.Background())
	require.NoError(t, err)
	require.Empty(t, out, "models without a reference price must not be published with a fabricated price")
}
