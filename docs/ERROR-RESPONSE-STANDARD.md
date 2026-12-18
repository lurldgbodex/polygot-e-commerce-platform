# Error response standard

## Why this document exists

Every service in this project speaks a different language and uses a different framework. Without a shared error contract, each service invents its own error shape.

The Next.js client then needs four different error-parsing branches. A downstream service calling another service needs four different error handlers. Logging and alerting pipelines need four different parsers. This compounds every time a new service is added.

This document defines one error shape, one set of conventions, and one implementation pattern per service. Every service implements this. Nothing deviates without a written reason.

The shape is based on **RFC 7807 — Problem Details for HTTP APIs**. It is an IETF standard specifically designed for this problem. Using it means the shape is not invented here and any engineer who has worked with RFC 7807 before will recognise it immediately.

---

## The canonical error shape

```json
{
  "type": "https://errors.yourproject.com/catalog/product-not-found",
  "title": "Product not found",
  "status": 404,
  "detail": "No product exists with id 'abc-123'.",
  "instance": "/products/abc-123",
  "trace_id": "4bf92f3577b34da6a3ce929d0e0e4736",
  "timestamp": "2026-07-03T10:22:11.000Z",
  "errors": null
}
```

Content-Type header on every error response: `application/problem+json`

### Field definitions

| Field       | Type            | Required    | Description                                                                                                                                                                                                        |
| ----------- | --------------- | ----------- | ------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------ |
| `type`      | URI string      | Yes         | A stable URI that identifies this error class. Must resolve to human-readable docs if fetched. Never changes for a given error class — clients may key logic on it.                                                |
| `title`     | string          | Yes         | Short, human-readable summary of the error class. Same for every occurrence of this error type. Not the detail — does not include dynamic values.                                                                  |
| `status`    | integer         | Yes         | The HTTP status code. Repeated in the body so consumers who log the body don't lose the status.                                                                                                                    |
| `detail`    | string          | Yes         | Human-readable explanation specific to _this_ occurrence. May include dynamic values (the bad ID, the violated constraint). Safe to show in logs. Not guaranteed safe to show to end users (use `title` for that). |
| `instance`  | URI string      | Yes         | The URI of the request that produced this error. Use the request path + query string. Enables log correlation without a trace ID.                                                                                  |
| `trace_id`  | string          | Yes         | The OpenTelemetry trace ID propagated from the gateway. Joins this error to the full distributed trace.                                                                                                            |
| `timestamp` | ISO 8601 string | Yes         | UTC time the error was generated.                                                                                                                                                                                  |
| `errors`    | array or null   | Conditional | Present (non-null) only for validation errors (HTTP 422). Contains one object per violated field. Null for all other error types. See validation errors below.                                                     |

### Fields you must NOT include

- Stack traces. Never in HTTP responses - they leak implementation details and are a security risk. Log them server-side, trace them by `trace_id`.
- Internal error codes from your ORM, database driver, or framework. Map them to your error types before they leave the service boundary.
- Passwords, tokens, PII, or any value from user input that could be reflected in an error (XSS and information-disclosure risk).

---

## Validation error shape

When input fails validation (HTTP 422 Unprocessable Entity), the `errors` array is populated. Each element describes one violated field:

```json
{
  "type": "https://errors.yourproject.com/validation-error",
  "title": "Validation failed",
  "status": 422,
  "detail": "The request body contains 2 validation errors.",
  "instance": "/orders",
  "trace_id": "4bf92f3577b34da6a3ce929d0e0e4736",
  "timestamp": "2026-07-03T10:22:11.000Z",
  "errors": [
    {
      "field": "items[0].quantity",
      "message": "Must be a positive integer.",
      "code": "invalid_value"
    },
    {
      "field": "shipping_address.postcode",
      "message": "Postcode is required.",
      "code": "required"
    }
  ]
}
```

`field` uses dot-notation with bracket syntax for arrays.
`code` is a stable, machine-readable string (never changes for a given violation type — clients can
branch on it).
`message` is human-readable and may be displayed in a UI.

### Standard `code` values

| Code             | When to use                                                                     |
| ---------------- | ------------------------------------------------------------------------------- |
| `required`       | Field is absent or null but must be present                                     |
| `invalid_type`   | Field is the wrong type (string where int expected)                             |
| `invalid_value`  | Field is the right type but fails a constraint (negative quantity, future date) |
| `invalid_format` | Field fails a format check (bad email, bad UUID)                                |
| `too_long`       | String exceeds max length                                                       |
| `too_short`      | String is below min length                                                      |
| `out_of_range`   | Numeric value outside allowed range                                             |

---

## Standard error types and HTTP status codes

These are the `type` URIs the project uses. No service should invent a new one without adding it to this table first.

### 4xx — Client errors

| type (suffix)       | HTTP | When to use                                                                                |
| ------------------- | ---- | ------------------------------------------------------------------------------------------ |
| `/validation-error` | 422  | Request body or query params fail validation                                               |
| `/not-found`        | 404  | The requested resource does not exist                                                      |
| `/unauthorized`     | 401  | No valid auth token presented                                                              |
| `/forbidden`        | 403  | Valid token, but insufficient permissions for this resource                                |
| `/conflict`         | 409  | State conflict — duplicate idempotency key with different payload, optimistic lock failure |
| `/gone`             | 410  | Resource existed but has been permanently deleted                                          |
| `/rate-limited`     | 429  | Too many requests. Always include `Retry-After` header in seconds.                         |
| `/bad-request`      | 400  | Malformed request that cannot be parsed (invalid JSON, missing Content-Type)               |
| `/payment-required` | 402  | Payment declined or plan limit exceeded                                                    |

### 5xx — Server errors

| type (suffix)          | HTTP | When to use                                                                                           |
| ---------------------- | ---- | ----------------------------------------------------------------------------------------------------- |
| `/internal-error`      | 500  | Unhandled exception, unexpected state. Never include internal detail in the response body.            |
| `/service-unavailable` | 503  | Downstream dependency unavailable (embedding API down, DB unreachable). Include `Retry-After` header. |
| `/timeout`             | 504  | A downstream call exceeded its timeout budget.                                                        |

Full type URI: `https://errors.yourproject.com{suffix}`
Example: `https://errors.yourproject.com/not-found`

---

## Service-specific prefixes for `type`

When a 404 in the Catalog service and a 404 in the Orders service need to be distinguishable in logs (and they do — "product not found" vs "order not found" are different alert categories), use a service prefix in the type:

```
https://errors.yourproject.com/catalog/product-not-found
https://errors.yourproject.com/orders/order-not-found
https://errors.yourproject.com/auth/user-not-found
```

Generic types (validation errors, internal errors) use no service prefix — they are identical in shape across every service.

---

## What the client (Next.js) does with this

The client has a single error-parsing utility shared across all API calls:

```typescript
// lib/api-error.ts

export interface ProblemDetail {
  type: string;
  title: string;
  status: number;
  detail: string;
  instance: string;
  trace_id: string;
  timestamp: string;
  errors: ValidationError[] | null;
}

export interface ValidationError {
  field: string;
  message: string;
  code: string;
}

export class ApiError extends Error {
  constructor(public readonly problem: ProblemDetail) {
    super(problem.detail);
    this.name = "ApiError";
  }

  get isNotFound() {
    return this.problem.status === 404;
  }
  get isUnauthorized() {
    return this.problem.status === 401;
  }
  get isValidation() {
    return this.problem.status === 422;
  }
  get traceId() {
    return this.problem.trace_id;
  }
}

export async function parseApiError(response: Response): Promise<ApiError> {
  const contentType = response.headers.get("content-type") ?? "";

  if (contentType.includes("application/problem+json")) {
    const problem = (await response.json()) as ProblemDetail;
    return new ApiError(problem);
  }

  // Service returned something non-standard — wrap it so the caller
  // always gets an ApiError regardless
  return new ApiError({
    type: "https://errors.yourproject.com/internal-error",
    title: "Unexpected error format",
    status: response.status,
    detail: `Service returned status ${response.status} with non-standard body.`,
    instance: response.url,
    trace_id: response.headers.get("x-trace-id") ?? "unknown",
    timestamp: new Date().toISOString(),
    errors: null,
  });
}

// Usage in any server action or data-fetching function:
//
// const res = await fetch('/api/products/abc-123')
// if (!res.ok) throw await parseApiError(res)
```

The single `parseApiError` function means every API call in the entire Next.js app gets the same error type, the same properties, and the same trace ID. One error boundary can catch all of them.

---

## CI error-shape contract test

For each service, use test fixtures to send a request to an unknown route (404),
submit an invalid value to a validated endpoint (422), and trigger a controlled
internal error (500). Send a known `x-trace-id` with every request.

For each response, assert the HTTP status and `application/problem+json` media
type. Parse the body and check that all required fields in the checklist below
are present, that its `status` matches the HTTP status, and that its `trace_id`
matches the request header. Assert that the 422 response contains field errors
and that the 404 and 500 responses use `errors: null`. For the 500 response,
also assert that no raw exception message or stack trace is exposed.

## Summary: what every service must do

1. Register a global error handler / exception filter that catches everything.
2. Respond with `Content-Type: application/problem+json` on every error.
3. Include all required fields: `type`, `title`, `status`, `detail`, `instance`, `trace_id`, `timestamp`.
4. Populate `errors` array for 422 only; set to `null` for all other status codes.
5. Never include a stack trace, ORM error detail, or raw exception message in a 5xx response body.
6. Always read `trace_id` from the inbound `x-trace-id` header and echo it in the response body.
7. Pass the contract test above in CI before merging any PR.
