// Issue #148 — `<Form>` type-checks as the documentation writes it, under
// `strict` with React's own types: the children function's `errors`,
// `processing` and `failure` are typed (no implicit `any`), a generated
// server-function accessor is accepted as `action`, and the props the
// component owns are refused.

import { Form, type FormFailure, type FormState } from "ruact/server-functions-runtime";

// The accessor shape the codegen emits for an action.
declare const createPost: ((args?: FormData | Record<string, unknown>) => Promise<unknown>) &
  ((formData: FormData) => Promise<void>);

export function PostForm() {
  return (
    <Form action={createPost} className="post-form" data-turbo-confirm="Save the post?">
      {({ errors, processing }) => (
        <>
          <input name="post[title]" />
          {errors.title}
          <button disabled={processing}>Save</button>
        </>
      )}
    </Form>
  );
}

export function CommentForm({ refresh }: { refresh: () => Promise<void> }) {
  return (
    <Form action={createPost} resetOnSuccess onSuccess={() => refresh()} showFailure={false}>
      {({ errors, processing, failure }) => {
        const messages: string[] | undefined = errors.body;
        const busy: boolean = processing;
        const status: number | null = failure?.status ?? null;
        return (
          <>
            <textarea name="comment[body]" aria-busy={busy} />
            {messages?.map((message) => <p key={message}>{message}</p>)}
            {failure && <p role="alert">{failure.mayBeSaved ? "Maybe saved" : `Refused (${status})`}</p>}
          </>
        );
      }}
    </Form>
  );
}

// Plain children are accepted too.
export const plain = (
  <Form action={createPost}>
    <input name="post[title]" />
  </Form>
);

// The state's shape, as a children function receives it.
declare const state: FormState;
const failure: FormFailure | null = state.failure;
void failure;
// @ts-expect-error — the messages are read, not written.
state.errors.title = ["changed"];

// @ts-expect-error — `action` is required.
export const missingAction = <Form>{null}</Form>;

// @ts-expect-error — `onSubmit` belongs to the component.
export const ownSubmit = <Form action={createPost} onSubmit={() => {}} />;

// @ts-expect-error — `action` is a server function, not a URL.
export const urlAction = <Form action="/posts" />;

// @ts-expect-error — `processing` is a boolean.
export const wrongState = <Form action={createPost}>{({ processing }) => processing.toFixed()}</Form>;

// Issue #149 — live validation is a boolean prop.
export const live = (
  <Form action={createPost} liveValidation>
    {({ errors }) => <input name="post[title]" aria-invalid={errors.title !== undefined} />}
  </Form>
);

// @ts-expect-error — `liveValidation` is a boolean.
export const liveString = <Form action={createPost} liveValidation="yes" />;
