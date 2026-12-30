// Shared slot validation policy for PATCH and first-boot deploy import:
// catalog support checks, warning texts, effort/mode checks and refusals live
// here once. Callers map refusal details to their own response or skip log.
import {
  PROVIDERS,
  SOURCE_AGENT_CLI,
  agentSupportsProvider,
  getAgentDefinition,
  modesConflict,
} from './catalog.mjs';
import { findCatalogEntry, validateEffort, validateMode } from './catalog-validation.mjs';
import { slotPublishedEntries } from './published-env.mjs';
import { slotEnvName } from './settings.mjs';
import { validateSessionEnvValue } from './validation.mjs';

function refusal(field, message, importDetail, warnings = []) {
  return { refusal: { field, message, importDetail }, warnings, refreshTarget: null };
}

// The session-env lines one slot publishes. PATCH and import validate these
// mapped values (provider-prefixed model and model-id modes included), not
// only the raw inputs.
export function validateSlotEnvEncoding(slot, { stage, position, maxLine }) {
  const failures = [];
  const check = (field, name, value) => {
    const reason = validateSessionEnvValue(name, value, maxLine);
    if (reason) failures.push({ field, name, value, reason });
  };
  const entries = slotPublishedEntries(slot, { stage, position });
  const modesName = slotEnvName('MODES', stage, position);
  let modesValue;
  for (const entry of entries) {
    if (entry.field === 'modes') {
      modesValue = entry.value;
      continue;
    }
    check(entry.field, entry.name, entry.value);
  }
  if (Array.isArray(slot.modes) && slot.modes.length > 0) {
    for (const mode of slot.modes) check('modes', modesName, mode);
    if (modesValue !== undefined) check('modes', modesName, modesValue);
  }
  return failures;
}

export function validateSlotAgainstCatalog({ catalog, slot, allowRefresh = false } = {}) {
  const warnings = [];
  let refreshTarget = null;
  const agentKnown = Boolean(getAgentDefinition(slot.agent));
  const providerKnown = PROVIDERS.includes(slot.provider);

  if (!agentKnown) {
    warnings.push({ field: 'agent', value: slot.agent, message: 'agent is not known' });
  }
  if (!providerKnown) {
    warnings.push({ field: 'provider', value: slot.provider, message: 'provider is not known' });
  } else if (agentKnown && !agentSupportsProvider(slot.agent, slot.provider)) {
    return refusal(
      'provider',
      `provider ${slot.provider} is not supported by agent ${slot.agent}`,
      'provider is not supported by agent',
      warnings
    );
  }

  let missingModel = false;
  if (slot.model !== null) {
    const entry = agentKnown && providerKnown
      ? findCatalogEntry(catalog, slot.agent, slot.provider)
      : null;
    const listed = Boolean(entry && entry.models.some((model) => model.id === slot.model));
    if (listed) {
      // Verified by the agent's own list or by models.dev.
    } else if (entry && entry.source === SOURCE_AGENT_CLI) {
      if (allowRefresh) {
        missingModel = true;
        refreshTarget = { agent: slot.agent, provider: slot.provider };
      } else if (entry.problem) {
        // A cached list served after a failed refresh cannot verify or
        // refuse a model; only a current agent list is authoritative.
        warnings.push({ field: 'model', value: slot.model, message: 'model could not be verified' });
      } else {
        return refusal(
          'model',
          `model ${slot.model} is not listed by agent ${slot.agent} for provider ${slot.provider}`,
          'model is not listed by agent for provider',
          warnings
        );
      }
    } else {
      warnings.push({ field: 'model', value: slot.model, message: 'model could not be verified' });
    }
  }

  if (slot.effort !== null && !missingModel) {
    const effortSupport = validateEffort(catalog, {
      agent: slot.agent,
      provider: slot.provider,
      model: slot.model ?? undefined,
      effort: slot.effort,
    });
    if (effortSupport.state === 'unsupported') {
      return refusal(
        'effort',
        `effort ${slot.effort} is not supported`,
        'effort is not supported',
        warnings
      );
    }
    // Providers have no separate effort capability in the catalog: for a
    // known agent/provider, the agent cap plus model metadata decide support.
    // Unknown agent or provider support still produces the unknown warning.
    const supportKnown = agentKnown
      && providerKnown
      && agentSupportsProvider(slot.agent, slot.provider);
    if (effortSupport.state === 'unknown' || !supportKnown) {
      warnings.push({ field: 'effort', value: slot.effort, message: 'effort support is not known' });
    }
  }

  if (slot.modes.length > 0) {
    if (modesConflict(slot.modes)) {
      return refusal(
        'modes',
        'modes fast and ultrafast cannot be used in the same slot',
        'modes fast and ultrafast cannot be used in the same slot',
        warnings
      );
    }
    if (!missingModel) {
      const unknownModes = [];
      for (const mode of slot.modes) {
        const support = validateMode(catalog, {
          agent: slot.agent,
          provider: slot.provider,
          model: slot.model ?? undefined,
          mode,
        });
        if (support.state === 'unsupported') {
          return refusal(
            'modes',
            `mode ${mode} is not supported`,
            'a mode is not supported',
            warnings
          );
        }
        if (support.state === 'unknown') unknownModes.push(mode);
      }
      if (unknownModes.length > 0) {
        warnings.push({
          field: 'modes',
          value: [...new Set(unknownModes)].join(','),
          message: 'mode support is not known',
        });
      }
    }
  }

  return { refusal: null, warnings, refreshTarget };
}
