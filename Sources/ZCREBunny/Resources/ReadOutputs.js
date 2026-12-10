// 기능 분류: 사용자가 선택한 완료 작업의 결과만 조회. 토큰은 WebKit 내부에 유지한다.
if (!["https://www.zcre.co.kr", "https://zcre.co.kr"].includes(location.origin)) throw new Error("authentication");
const clerk = window.Clerk;
const user = clerk?.user?.id, session = clerk?.session?.id, org = clerk?.organization?.id ?? null;
const same = () => window.Clerk?.user?.id === user && window.Clerk?.session?.id === session && (window.Clerk?.organization?.id ?? null) === org;
if (!user || !session || `${user}:${org ?? 'personal'}` !== workspaceKey || !/^[a-zA-Z0-9_-]{1,200}$/.test(requestID)) throw new Error("authentication");
const controller = new AbortController();
window.__zcreSupporterOutputAbort?.abort();
window.__zcreSupporterOutputAbort = controller;
const timer = setTimeout(() => controller.abort(), 15000);
const readJSON = async response => {
    const maxBytes = 1024 * 1024;
    const contentType = (response.headers.get("content-type") ?? "").toLowerCase();
    const advertised = Number(response.headers.get("content-length") ?? 0);
    if (contentType && !contentType.includes("application/json")) throw new Error("invalidResponse");
    if (Number.isFinite(advertised) && advertised > maxBytes) throw new Error("invalidResponse");
    if (!response.body?.getReader) {
        const text = await response.text();
        if (new TextEncoder().encode(text).byteLength > maxBytes) throw new Error("invalidResponse");
        return JSON.parse(text);
    }
    const reader = response.body.getReader();
    const decoder = new TextDecoder();
    let size = 0, text = "";
    while (true) {
        const { value, done } = await reader.read();
        if (done) break;
        size += value.byteLength;
        if (size > maxBytes) { await reader.cancel(); throw new Error("invalidResponse"); }
        text += decoder.decode(value, { stream: true });
    }
    text += decoder.decode();
    return JSON.parse(text);
};
const safeText = (value, max, pattern = null) => typeof value === "string" && value.length > 0 && value.length <= max && !/[\u0000-\u001f\u007f]/.test(value) && (!pattern || pattern.test(value));
try {
    const token = await clerk.session.getToken();
    if (!same() || !token) throw new Error("authentication");
    const response = await fetch(`/api/v1/requests/${encodeURIComponent(requestID)}/outputs`, {
        method: "GET", credentials: "same-origin", redirect: "error", cache: "no-store",
        headers: { Authorization: `Bearer ${token}`, Accept: "application/json" }, signal: controller.signal
    });
    if (!same()) throw new Error("accountChanged");
    if (!response.ok) return JSON.stringify({ error: response.status, retryAfter: response.headers.get("retry-after") });
    const payload = await readJSON(response);
    if (!same() || !Array.isArray(payload.outputs)) throw new Error("invalidResponse");
    // 프롬프트·입력 파일·인증 정보는 반환하지 않고 결과 링크만 메모리로 전달한다.
    const outputs = payload.outputs.slice(0, 64).map(o => ({
        id: o.output_id, mediaType: o.media_type ?? null, contentType: o.content_type ?? null,
        url: o.delivery_url ?? o.presigned_url, originalURL: o.original_delivery_url ?? null,
        expires: o.expires_in_seconds ?? null
    }));
    if (outputs.some(o => !safeText(o.id, 200, /^[A-Za-z0-9_-]+$/) ||
        (o.mediaType !== null && !safeText(o.mediaType, 64, /^[A-Za-z0-9._+-]+$/)) ||
        (o.contentType !== null && !safeText(o.contentType, 128, /^[A-Za-z0-9._+;/=-]+$/)) ||
        !safeText(o.url, 8192) || (o.originalURL !== null && !safeText(o.originalURL, 8192)) ||
        (o.expires !== null && (!Number.isFinite(o.expires) || o.expires < 0 || o.expires > 604800)))) throw new Error("invalidResponse");
    return JSON.stringify({ outputs });
} finally { clearTimeout(timer); }
