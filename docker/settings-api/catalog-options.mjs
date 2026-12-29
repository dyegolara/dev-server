// GET /v1/options response shape. Node built-ins only.
import { loadCatalog } from './catalog-lists.mjs';

export function optionsResponse(catalog) {
  return {
    stages: [...catalog.stages],
    slotPositions: [...catalog.slotPositions],
    agents: catalog.agents.map((agent) => ({
      id: agent.id,
      installed: agent.installed,
      favoredProvider: agent.favoredProvider,
      providers: agent.providers.map((provider) => ({
        id: provider.id,
        models: provider.models.map((model) => ({
          id: model.id,
          efforts: [...model.efforts],
          modes: model.modes.map((mode) => ({
            id: mode.id,
            source: mode.source,
            date: mode.date,
            problem: mode.problem,
          })),
        })),
        source: provider.source,
        date: provider.date,
        problem: provider.problem,
      })),
    })),
  };
}

export async function getOptions(options = {}) {
  return optionsResponse(await loadCatalog(options));
}
