"""Restricted GraphQL access for the public TicketRouter MLflow snapshot."""
from graphql import GraphQLError, parse
from graphql.language.ast import (
    FieldNode, FragmentDefinitionNode, FragmentSpreadNode,
    InlineFragmentNode, OperationDefinitionNode,
)

# MLflow 3.19.0 puts two read-only searches on its Mutation type.
# Only these verified search resolvers are allowed, not arbitrary mutations.
READ_FIELDS = {
    "query": {
        "mlflowGetExperiment", "mlflowGetRun", "mlflowSearchRuns",
        "mlflowGetMetricHistoryBulkInterval", "mlflowListArtifacts",
        "mlflowSearchModelVersions", "__typename",
    },
    "mutation": {"mlflowSearchRuns", "mlflowSearchDatasets"},
}


def allowed_graphql(payload):
    if not isinstance(payload, dict):
        return False
    query = payload.get("query")
    variables = payload.get("variables")
    if not isinstance(query, str) or len(query) > 131072:
        return False
    if variables is not None and not isinstance(variables, dict):
        return False
    try:
        document = parse(query, max_tokens=12000)
        operations = [d for d in document.definitions
                      if isinstance(d, OperationDefinitionNode)]
        if len(operations) != 1:
            return False
        operation = operations[0]
        name = operation.name.value if operation.name else None
        if payload.get("operationName") not in (None, name):
            return False
        fields = READ_FIELDS.get(operation.operation.value)
        if fields is None:
            return False
        fragments = {d.name.value: d for d in document.definitions
                     if isinstance(d, FragmentDefinitionNode)}
        if any(not isinstance(d, (OperationDefinitionNode, FragmentDefinitionNode))
               for d in document.definitions):
            return False

        # Follow root-level fragments and aliases using real field names.
        # Nested fields are constrained by MLflow's own GraphQL schema.
        pending = list(operation.selection_set.selections)
        seen = set()
        found = False
        while pending:
            node = pending.pop()
            if isinstance(node, FieldNode):
                if node.name.value not in fields:
                    return False
                found = True
            elif isinstance(node, InlineFragmentNode):
                pending.extend(node.selection_set.selections)
            elif isinstance(node, FragmentSpreadNode):
                key = node.name.value
                if key not in fragments:
                    return False
                if key not in seen:
                    seen.add(key)
                    pending.extend(fragments[key].selection_set.selections)
            else:
                return False
        return found
    except (GraphQLError, RecursionError, ValueError, TypeError):
        return False



class BoundedRequests:
    """Queue dynamic reads instead of starting many memory-heavy MLflow reads."""
    def __init__(self, app):
        import asyncio
        self.app = app
        self.gate = asyncio.Semaphore(1)
        # Return unused glibc heap pages after a request, when available.
        try:
            import ctypes
            self.trim = ctypes.CDLL("libc.so.6").malloc_trim
            self.trim.argtypes = [ctypes.c_size_t]
            self.trim.restype = ctypes.c_int
        except (OSError, AttributeError):
            self.trim = None

    async def __call__(self, scope, receive, send):
        if scope["type"] != "http" or scope.get("path", "").startswith(
            ("/static-files/", "/static/")
        ):
            return await self.app(scope, receive, send)
        # Read requests queue in arrival order; no client receives a capacity 503.
        async with self.gate:
            try:
                return await self.app(scope, receive, send)
            finally:
                if self.trim is not None:
                    self.trim(0)


def self_test():
    good = [
        'query MlflowGetExperimentQuery($input: MlflowGetExperimentInput!) @component(name:"MLflow.ExperimentRunTracking") { mlflowGetExperiment(input:$input) { experiment { experimentId name } } }',
        'query { mlflowSearchRuns(input:{}) { runs { info { runId } } } }',
        'mutation { mlflowSearchRuns(input:{}) { runs { info { runId } } } }',
        'mutation { mlflowSearchDatasets(input:{}) { apiError { code } } }',
        'query { ...F } fragment F on Query { alias: mlflowGetRun(input:{}) { run { info { runId } } } }',
    ]
    bad = [
        'mutation { mlflowCreateExperiment(input:{}) { __typename } }',
        'mutation { mlflowSearchRuns: mlflowCreateExperiment(input:{}) { __typename } }',
        'mutation { ...F } fragment F on Mutation { mlflowCreateExperiment(input:{}) { __typename } }',
        'query { mlflowGetExperiment(input:{}) { __typename } } mutation { testMutation(inputString:"x") { output } }',
        'query { __schema { types { name } } }',
        'subscription { mlflowSearchRuns { __typename } }',
        'not valid GraphQL',
    ]
    for query in good:
        assert allowed_graphql({"query": query}), query
    for query in bad:
        assert not allowed_graphql({"query": query}), query
    assert not allowed_graphql([{"query": good[0]}])
    assert not allowed_graphql({"query": good[0], "operationName": "other"})
    print("GraphQL read-only guard tests passed", flush=True)


if __name__ == "__main__":
    self_test()
else:
    from flask import jsonify, request
    from mlflow.server import app as flask_app
    from mlflow.server.fastapi_app import create_fastapi_app

    @flask_app.before_request
    def protect_graphql():
        if request.path == "/graphql":
            if (request.method != "POST" or request.args or
                    not request.is_json or
                    not allowed_graphql(request.get_json(silent=True))):
                return jsonify({"data": None, "errors": ["Public read-only dashboard"]}), 403

    app = BoundedRequests(create_fastapi_app())

