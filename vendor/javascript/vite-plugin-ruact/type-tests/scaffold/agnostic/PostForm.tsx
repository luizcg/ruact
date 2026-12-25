"use client";

// Post form — shared by `new` (initial == null) and `edit` (initial
// == the serialized record). DESIGN-SYSTEM-AGNOSTIC (Story 14.4 / FR103): every
// field renders a plain, native HTML control mapped to its attribute type
// (input / textarea / checkbox / select), labelled, with the FR98 server error
// on a line of its own beneath it — NO shadcn/ui, NO Tailwind, browser-default
// styling. A field with an error is marked `aria-invalid` and described by its
// messages (`aria-describedby`); a `references` field also shows what Rails
// reports on the association (a required `belongs_to` reports on `author`, not
// `author_id`).
// Submits through the v2 action accessors: createPost (POST /posts) or
// updatePost (PATCH /posts/:id). On success the controller drives navigation
// SERVER-SIDE via `redirect_to` (the `$redirect` the runtime follows) — there is
// no client URL building here. On a validation failure the SAME response carries
// the FR98 attribute-keyed `errors` map, surfaced inline per field (the client
// stays on the form). A request that fails gives the form back with the draft
// and a message saying whether the record may already be saved. (The richer
// shadcn controls are the opt-in `--shadcn` path — Story 14.5.)
//
// Client-side validation is intentionally NOT here — it is server-only with a
// full round-trip. The controlled `useState` keeps this dependency-free.
import { useState, type FormEvent } from "react";
import { createPost, updatePost } from "@/.ruact/server-functions";

type PostRow = { id: number; title: string | null; body: string | null; published: boolean | null; views: number | null; published_on: string | null; published_at: string | null; author_id: number | null };

type SaveFailure = { message: string; mayBeSaved: boolean };

// FR100 — opt-in call-site contract: `initial` is OPTIONAL (`new` omits it,
// `edit` passes the serialized record); each `references` field adds an
// optional `<name>Options` prop the new/edit views pass. A typo'd prop name
// fails at preprocess time instead of silently arriving as `undefined`.
export const __ruactContract = {
  props: { initial: "optional", authorOptions: "optional" },
};

// A save that fails rejects: with the response's `status` when the server
// answered with an error, without one when no response came back or a
// successful one could not be read. Without a status, or with a 408 or a 5xx,
// the server may have saved the record before the failure; any other status
// means it refused the request. (The form's own names start with `__`: a
// column's state variable never does.)
function __saveFailure(error: unknown, editing: boolean): SaveFailure {
  const status =
    error != null && typeof error === "object" && typeof (error as { status?: unknown }).status === "number"
      ? (error as { status: number }).status
      : null;
  if (status !== null && status !== 408 && status < 500) {
    return { message: `The server rejected the request (status ${status}).`, mayBeSaved: false };
  }
  const cause = status === null ? "The server did not confirm the save" : `The server answered ${status}`;
  const what = editing ? "your changes" : "the post";
  return { message: `${cause}: ${what} may already be saved.`, mayBeSaved: true };
}

export function PostForm({ initial = null, authorOptions = [] }: { initial?: PostRow | null; authorOptions?: { id: number; label: string }[] }) {
  // String-valued state: native controls bind `string` (numbers + refs arrive on
  // the row as numbers, so coerce here). The controller re-coerces.
  const [title, setTitle] = useState(String(initial?.title ?? ""));
  // String-valued state: native controls bind `string` (numbers + refs arrive on
  // the row as numbers, so coerce here). The controller re-coerces.
  const [body, setBody] = useState(String(initial?.body ?? ""));
  const [published, setPublished] = useState(Boolean(initial?.published ?? false));
  // String-valued state: native controls bind `string` (numbers + refs arrive on
  // the row as numbers, so coerce here). The controller re-coerces.
  const [views, setViews] = useState(String(initial?.views ?? ""));
  // String-valued state: native controls bind `string` (numbers + refs arrive on
  // the row as numbers, so coerce here). The controller re-coerces.
  const [publishedOn, setPublishedOn] = useState(String(initial?.published_on ?? ""));
  // String-valued state: native controls bind `string` (numbers + refs arrive on
  // the row as numbers, so coerce here). The controller re-coerces.
  const [publishedAt, setPublishedAt] = useState(String(initial?.published_at ?? ""));
  // String-valued state: native controls bind `string` (numbers + refs arrive on
  // the row as numbers, so coerce here). The controller re-coerces.
  const [authorId, setAuthorId] = useState(String(initial?.author_id ?? ""));
  // FR98 — keyed { [attr]: string[] }; `{}` means "no errors" (always present).
  const [errors, setErrors] = useState<Record<string, string[]>>({});
  const [saving, setSaving] = useState(false);
  // A request that failed: what the form says about it (null: none).
  const [__failure, __setFailure] = useState<SaveFailure | null>(null);

  async function handleSubmit(event: FormEvent) {
    event.preventDefault();
    setSaving(true);
    setErrors({});
    __setFailure(null);

    const payload = {
      title: title,
      body: body,
      published: published,
      views: views,
      published_on: publishedOn,
      published_at: publishedAt,
      author_id: authorId,
    };

    // On success the server returns a `$redirect` and the runtime navigates
    // away; on a validation failure we get the keyed `errors` map back instead.
    // A request that fails rejects: the form keeps the draft, says what
    // happened, and waits for the user to submit again.
    try {
      const result = (initial != null
        ? await updatePost({ id: initial.id, ...payload })
        : await createPost(payload)) as { errors?: Record<string, string[]> } | string | null;
      // A 2xx whose body is not JSON (a page from a proxy or a captive
      // portal) resolves as its text: the server did not confirm the save.
      if (typeof result === "string") {
        throw new Error("The save answered with a body that is not JSON");
      }
      if (result && result.errors) {
        setErrors(result.errors);
      }
    } catch (error) {
      globalThis.console.error(error);
      __setFailure(__saveFailure(error, initial != null));
    } finally {
      setSaving(false);
    }
  }

  // The messages for these keys of the errors map, in order. Only the map's
  // own keys count: it is a plain object, so `errors["constructor"]` would be
  // the Object function, not a field's messages.
  const errorsFor = (...attrs: string[]) =>
    attrs.flatMap((attr) => (Object.prototype.hasOwnProperty.call(errors, attr) ? errors[attr] : []));

  return (
    <form onSubmit={handleSubmit}>
      <h1>{initial != null ? `Edit Post #${initial.id}` : "New Post"}</h1>

      {errorsFor("base").length > 0 && (
        <ul>
          {errorsFor("base").map((message, i) => (
            <li key={i}>{message}</li>
          ))}
        </ul>
      )}

      <p>
        <label htmlFor="title">Title</label>
        <input
          id="title"
          type="text"
          value={title}
          onChange={(e) => setTitle(e.target.value)}
          disabled={saving}
          aria-invalid={errorsFor("title").length > 0}
          aria-describedby={errorsFor("title").length > 0 ? "title-error" : undefined}
        />
        {errorsFor("title").length > 0 && (
          <span id="title-error">
            {errorsFor("title").map((message, i) => (
              <span key={i}>
                <br />
                {message}
              </span>
            ))}
          </span>
        )}
      </p>

      <p>
        <label htmlFor="body">Body</label>
        <textarea
          id="body"
          value={body}
          onChange={(e) => setBody(e.target.value)}
          disabled={saving}
          aria-invalid={errorsFor("body").length > 0}
          aria-describedby={errorsFor("body").length > 0 ? "body-error" : undefined}
        />
        {errorsFor("body").length > 0 && (
          <span id="body-error">
            {errorsFor("body").map((message, i) => (
              <span key={i}>
                <br />
                {message}
              </span>
            ))}
          </span>
        )}
      </p>

      <p>
        <label htmlFor="published">
          <input
            id="published"
            type="checkbox"
            checked={published}
            onChange={(e) => setPublished(e.target.checked)}
            disabled={saving}
            aria-invalid={errorsFor("published").length > 0}
            aria-describedby={errorsFor("published").length > 0 ? "published-error" : undefined}
          />
          {" "}Published
        </label>
        {errorsFor("published").length > 0 && (
          <span id="published-error">
            {errorsFor("published").map((message, i) => (
              <span key={i}>
                <br />
                {message}
              </span>
            ))}
          </span>
        )}
      </p>

      <p>
        <label htmlFor="views">Views</label>
        <input
          id="views"
          type="number"
          value={views}
          onChange={(e) => setViews(e.target.value)}
          disabled={saving}
          aria-invalid={errorsFor("views").length > 0}
          aria-describedby={errorsFor("views").length > 0 ? "views-error" : undefined}
        />
        {errorsFor("views").length > 0 && (
          <span id="views-error">
            {errorsFor("views").map((message, i) => (
              <span key={i}>
                <br />
                {message}
              </span>
            ))}
          </span>
        )}
      </p>

      <p>
        <label htmlFor="published_on">Published on</label>
        <input
          id="published_on"
          type="date"
          value={publishedOn}
          onChange={(e) => setPublishedOn(e.target.value)}
          disabled={saving}
          aria-invalid={errorsFor("published_on").length > 0}
          aria-describedby={errorsFor("published_on").length > 0 ? "published_on-error" : undefined}
        />
        {errorsFor("published_on").length > 0 && (
          <span id="published_on-error">
            {errorsFor("published_on").map((message, i) => (
              <span key={i}>
                <br />
                {message}
              </span>
            ))}
          </span>
        )}
      </p>

      <p>
        <label htmlFor="published_at">Published at</label>
        <input
          id="published_at"
          type="datetime-local"
          value={publishedAt}
          onChange={(e) => setPublishedAt(e.target.value)}
          disabled={saving}
          aria-invalid={errorsFor("published_at").length > 0}
          aria-describedby={errorsFor("published_at").length > 0 ? "published_at-error" : undefined}
        />
        {errorsFor("published_at").length > 0 && (
          <span id="published_at-error">
            {errorsFor("published_at").map((message, i) => (
              <span key={i}>
                <br />
                {message}
              </span>
            ))}
          </span>
        )}
      </p>

      <p>
        <label htmlFor="author_id">Author</label>
        {/* Eager native <select> of controller-provided options (ivar → `authorOptions`
            prop). For a parent set larger than the generator's REFERENCE_OPTIONS_LIMIT,
            swap this for a server-search combobox backed by a parent-options read
            query (opt-in follow-up — that query is out of this scaffold's scope
            since the parent model isn't scaffolded here). */}
        <select
          id="author_id"
          value={authorId}
          onChange={(e) => setAuthorId(e.target.value)}
          disabled={saving}
          aria-invalid={errorsFor("author_id", "author").length > 0}
          aria-describedby={errorsFor("author_id", "author").length > 0 ? "author_id-error" : undefined}
        >
          <option value="">Select author</option>
          {authorOptions.map((option) => (
            <option key={option.id} value={String(option.id)}>
              {option.label}
            </option>
          ))}
        </select>
        {errorsFor("author_id", "author").length > 0 && (
          <span id="author_id-error">
            {errorsFor("author_id", "author").map((message, i) => (
              <span key={i}>
                <br />
                {message}
              </span>
            ))}
          </span>
        )}
      </p>

      {__failure != null && (
        <p role="alert">
          {__failure.message}
          {__failure.mayBeSaved && initial == null && (
            <span>
              {" "}Check the <a href="/posts" target="_blank" rel="noopener">list of posts</a> (it opens in a new tab) before you submit again, or it may be saved twice.
            </span>
          )}
        </p>
      )}

      <p>
        <button type="submit" disabled={saving}>
          {saving ? "Saving…" : initial != null ? "Update post" : "Create post"}
        </button>
        {" "}
        <a href={initial != null ? `/posts/${initial.id}` : "/posts"}>Cancel</a>
      </p>
    </form>
  );
}
