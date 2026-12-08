%dw 2.0

fun headers(clientId, clientSecret, trace) = {
    client_id: clientId, client_secret: clientSecret, "x-correlation-id": trace
}

fun responseBody(response) =
    if (response.body is Object) response.body else {}

fun sameId(left, right) =
    left != null and right != null and (left as String) == (right as String)

fun sameMerge(work, row) =
    sameId(row.mergeId, work.merge_id) and sameId(row.generationId, work.merge_id)
        and sameId(row.sourceDbId, work.source_db_id)

fun result(outcome, response, row, code) = {
    outcome: outcome,
    evidence: {
        httpStatus: response.status,
        code: code,
        transportError: response.error default null,
        yrgState: row.estado default null,
        destinationDbId: row.destinoDbId default null,
        copyStatus: row.validacionCopia default null
    }
}

fun postResult(work, response) = do {
    var body = responseBody(response)
    var row = body.data.recurso default {}
    var err = body.errors[0] default {}
    var outcome = if (response.status == 202 and sameMerge(work, row) and row.estado == "EN_COLA") "ACCEPTED"
        else if (response.status == 409 and err.code == "YRG-MRG-002" and sameId(err.valor, work.merge_id)) "DUPLICATE"
        else if (response.status == 200 and row.estado == "NO_INICIADO") "HOLD"
        else "UNCONFIRMED"
    ---
    result(outcome, response, row, err.code default null)
}

fun pollResult(work, response, expectedDestination) = do {
    var body = responseBody(response)
    var row = body.data default {}
    var errorCode = body.errors[0].code default null
    var outcome = if (response.status != 200) "UNCONFIRMED"
        else if (not sameMerge(work, row)) "HOLD"
        else if (row.estado == "TERMINADO")
            if (sameId(row.destinoDbId, expectedDestination)) "CONFIRMED" else "HOLD"
        else if (row.estado == "FALLIDO") "HOLD"
        else if (["EN_COLA", "EN_CURSO"] contains row.estado) "PENDING"
        else "UNCONFIRMED"
    ---
    result(outcome, response, row, errorCode)
}
