// HTTP-layer response helpers shared by the PATCH and key handlers.

// Shared post-commit publish failure response for PATCH and key handlers.
export function publishFailureResponse(publish) {
  if (!publish || publish.ok !== false) return null;
  const problem =
    typeof publish.problem === 'string' && publish.problem !== ''
      ? publish.problem
      : 'session env publish failed';
  return { status: 500, body: { error: problem, problem, field: 'publish' } };
}
