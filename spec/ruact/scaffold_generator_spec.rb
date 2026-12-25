# frozen_string_literal: true

require "spec_helper"
require "tmpdir"
require "fileutils"
require "stringio"
require "open3"
require "json"
require "generators/ruact/scaffold/scaffold_generator"

# Story 10.1 — the `ruact:scaffold` generator. These specs run the REAL
# generator into a `Dir.mktmpdir` (mirroring the install_generator_spec
# "real generator invocation" precedent) and assert on the rendered template
# CONTENT — the v2 contract markers — not just file existence.
RSpec.describe Ruact::Generators::ScaffoldGenerator, :story_10_1 do # rubocop:disable RSpec/SpecFilePathFormat
  let(:app_root) { Dir.mktmpdir("ruact_scaffold_spec") }

  after { FileUtils.rm_rf(app_root) }

  before do
    FileUtils.mkdir_p(File.join(app_root, "config"))
    File.write(File.join(app_root, "config/routes.rb"),
               "Rails.application.routes.draw do\nend\n")
  end

  def silently
    original = $stdout
    $stdout = StringIO.new
    yield
  ensure
    $stdout = original
  end

  def build(args, options = {})
    described_class.new(args, options, destination_root: app_root)
  end

  # Runs the generator's file-producing task methods in their declared order.
  def run_scaffold(args = %w[Post title:string body:text published:boolean], options = {})
    gen = build(args, options)
    silently do
      gen.create_controller
      gen.add_resource_route
      gen.create_queries
      gen.add_query_route
      gen.create_views
      gen.create_components
      gen.create_smoke_spec
      gen.create_controller_test
    end
    gen
  end

  def read(relative_path)
    File.read(File.join(app_root, relative_path))
  end

  describe "files produced (AC1)" do
    before { run_scaffold }

    it "creates every file of the skeleton", :aggregate_failures do
      %w[
        app/controllers/posts_controller.rb
        config/routes.rb
        app/javascript/components/PostList.tsx
        app/javascript/components/PostForm.tsx
        app/javascript/components/PostDeleteDialog.tsx
        app/views/posts/index.html.erb
        app/views/posts/show.html.erb
        app/views/posts/new.html.erb
        app/views/posts/edit.html.erb
        spec/requests/posts_spec.rb
      ].each do |path|
        expect(File).to exist(File.join(app_root, path)), "expected #{path} to be generated"
      end
    end

    it "injects `resources :posts` into config/routes.rb" do
      expect(read("config/routes.rb")).to include("resources :posts")
    end
  end

  describe "controller v2 contract (AC3)" do
    before { run_scaffold }

    let(:controller) { read("app/controllers/posts_controller.rb") }

    it "is a PLURAL resource controller class (Zeitwerk-correct)" do
      expect(controller).to include("class PostsController < ApplicationController")
    end

    it "includes Ruact::Server" do
      expect(controller).to include("include Ruact::Server")
    end

    # Story 17.0g — island mode is the install default, so the concern is no
    # longer on ApplicationController: the generated controller includes it, and
    # BEFORE Ruact::Server (the CSRF ordering note in the template).
    it "includes Ruact::Controller before Ruact::Server", :story_17_0g do
      expect(controller.index("include Ruact::Controller")).to be < controller.index("include Ruact::Server")
    end

    it "does NOT include ActionController::Live (no Suspense in the skeleton)" do
      expect(controller).not_to include("ActionController::Live")
    end

    it "sets ivars on GET actions with no explicit ruact_render call", :aggregate_failures do
      expect(controller).to include("@posts = Post.order(Post.arel_table[Post.primary_key].desc)")
      # No real `ruact_render` CALL (the doc comment mentions it inside backticks).
      expect(controller).not_to match(/^\s*ruact_render\b/)
    end

    it "drives navigation server-side via redirect_to on create/update success", :aggregate_failures do
      expect(controller).to include("redirect_to post")
    end

    it "surfaces the FR98 keyed errors map on the failure path" do
      expect(controller).to include("ruact_errors(post)")
    end

    it "reads strong-params explicitly and coerces booleans" do
      expect(controller).to include("ActiveModel::Type::Boolean.new.cast(params[:published])")
    end

    it "defaults to the raw :id finder (RESTful, live)" do
      expect(controller).to include("Post.find(params[:id])")
    end

    # Issue #115 — the signed-reference alternative is in the scaffold guide;
    # the controller says why the raw :id matters and points there.
    it "keeps signed references out of the live code, and points at the guide", :aggregate_failures do
      expect(controller).to include("Records are found by the `:id` in the URL")
      expect(controller).to include('"Signed references" in the scaffold guide')
      expect(controller).not_to include("# def publish")
      # No LIVE signed-id surface leaks (every occurrence is on a comment line).
      controller.each_line do |line|
        if line.include?("Ruact.signed_global_id") || line.include?("Ruact.locate_signed")
          expect(line).to match(/\A\s*#/)
        end
      end
    end
  end

  describe "ERB views render components from ivars, no as_json (AC1, AC2)" do
    before { run_scaffold }

    it "index serializes the ivar to rows and renders <PostList>", :aggregate_failures do
      index = read("app/views/posts/index.html.erb")
      expect(index).to include("<PostList posts={rows} />")
      expect(index).to include("@posts.map")
      # No real `.as_json` call (the doc comment mentions "no as_json").
      expect(index).not_to match(/\.as_json/)
    end

    it "new renders a bare <PostForm />" do
      expect(read("app/views/posts/new.html.erb")).to include("<PostForm />")
    end

    it "edit renders <PostForm initial={...}> from the serialized record", :aggregate_failures do
      edit = read("app/views/posts/edit.html.erb")
      expect(edit).to include("<PostForm initial={initial} />")
      expect(edit).not_to match(/\.as_json/)
    end

    it "show is a plain Rails view reading @post" do
      expect(read("app/views/posts/show.html.erb")).to include("@post")
    end
  end

  describe "typed .tsx components by default (AC1, AC7)" do
    before { run_scaffold }

    it "List: use client, FR100 contract, FR99 row type, delegates delete", :aggregate_failures do
      list = read("app/javascript/components/PostList.tsx")
      expect(list).to start_with(%("use client";))
      expect(list).to include("export const __ruactContract")
      expect(list).to include("type PostRow = {")
      expect(list).to include('import { PostDeleteDialog } from "./PostDeleteDialog"')
    end

    it "Form: imports only the action accessors, typed, contract-carrying", :aggregate_failures do
      form = read("app/javascript/components/PostForm.tsx")
      expect(form).to include('import { createPost, updatePost } from "@/.ruact/server-functions"')
      expect(form).to include("export const __ruactContract")
      expect(form).to include("type PostRow = {")
      expect(form).not_to include("useQuery")
    end

    # Story 14.5 — re-pointed at the --shadcn path: regenerate the default model
    # under `--shadcn` (force-overwriting the agnostic `before` output) so the
    # controlled shadcn AlertDialog is asserted.
    it "DeleteDialog: a controlled AlertDialog (onConfirm-driven), contract-carrying", :aggregate_failures do
      # Story 10.4 — the dialog no longer imports destroyPost (the List's
      # RowActions owns the destroy call + provides onConfirm); the dialog is a
      # controlled shadcn AlertDialog.
      run_scaffold(%w[Post title:string body:text published:boolean], shadcn: true, force: true)
      dialog = read("app/javascript/components/PostDeleteDialog.tsx")
      expect(dialog).to include('from "@/components/ui/alert-dialog"')
      expect(dialog).not_to include("import { destroyPost }")
      expect(dialog).to include("export const __ruactContract")
    end
  end

  describe "--javascript opt-out emits untyped .jsx (AC7)" do
    before { run_scaffold(%w[Post title:string published:boolean], javascript: true) }

    it "emits .jsx, never .tsx", :aggregate_failures do
      %w[PostList PostForm PostDeleteDialog].each do |name|
        expect(File).to exist(File.join(app_root, "app/javascript/components/#{name}.jsx"))
        expect(File).not_to exist(File.join(app_root, "app/javascript/components/#{name}.tsx"))
      end
    end

    it "forfeits the TS-only FR99 types and FR100 contract, and says so", :aggregate_failures do
      form = read("app/javascript/components/PostForm.jsx")
      expect(form).not_to include("__ruactContract")
      expect(form).not_to include("type PostRow")
      expect(form).to include("Generated with --javascript: plain JavaScript")
    end
  end

  # ---------------------------------------------------------------------------
  # Story 10.2 / 10.2b — the List: a dep-free shadcn `table` primitive (10.2b
  # moved it off the `@tanstack/react-table` DataTable recipe) + a generated
  # client-side sort + a client-driven search query.
  # ---------------------------------------------------------------------------

  # Story 14.5 — re-pointed at the --shadcn path: the shadcn List table primitive
  # is restored from behind the flag. The agnostic equivalents stay in :story_14_4.
  describe "List is a shadcn table primitive (Story 10.2b AC1, AC2, AC3, AC4)" do
    before do
      run_scaffold(%w[Post title:string body:text published:boolean views:integer published_at:datetime],
                   shadcn: true)
    end

    let(:list) { read("app/javascript/components/PostList.tsx") }

    it "imports the shadcn `table` primitive + the other shadcn primitives", :aggregate_failures do
      expect(list).to include(<<~TS.strip)
        import {
          Table,
          TableBody,
          TableCell,
          TableHead,
          TableHeader,
          TableRow,
        } from "@/components/ui/table";
      TS
      expect(list).to include('import { Badge } from "@/components/ui/badge"')
      expect(list).to include('import { Button } from "@/components/ui/button"')
      expect(list).to include('from "@/components/ui/dropdown-menu"')
    end

    it "drives the sort from a small generated useState + comparator, no table engine (AC2)",
       :aggregate_failures do
      # sort state: the active key + direction (or null = unsorted)
      expect(list).to include('const [sort, setSort] = useState<{ key: string; dir: "asc" | "desc" } | null>(null);')
      # a generated comparator over the rows array (not the @tanstack engine API)
      expect(list).to include("function compareRows(")
      # date columns compare by epoch time; the generated date-keys set
      expect(list).to include('const DATE_KEYS = new Set<string>(["published_at"]);')
      expect(list).to include("new Date(String(av)).getTime() - new Date(String(bv)).getTime()")
      # numbers numerically, booleans false<true, strings via localeCompare
      expect(list).to include("result = av - bv;")
      expect(list).to include("result = Number(av) - Number(bv);")
      expect(list).to include("result = String(av).localeCompare(String(bv));")
      # null/undefined always sort LAST, before the direction flip
      expect(list).to include("if (av == null) return 1;")
      expect(list).to include("if (bv == null) return -1;")
      expect(list).to include('return sort.dir === "desc" ? -result : result;')
      # always sorts a COPY — never mutates the source/prop array
      expect(list).to include("const sortedRows = sort ? [...rows].sort((a, b) => compareRows(a, b, sort)) : rows;")
    end

    it "renders a `table`-primitive header/body, reading row.<attr> directly (AC1)", :aggregate_failures do
      expect(list).to include("<Table>")
      expect(list).to include("<TableHeader>")
      expect(list).to include("<TableBody>")
      expect(list).to include("{sortedRows.map((row) => (")
      expect(list).to include("<TableRow key={row.id}>")
      # clickable header toggles the generated sort (no column.toggleSorting)
      expect(list).to include('onClick={() => toggleSort("views")}')
      # numeric column headers keep the right-aligned wrapper preserved from 10.2
      expect(list).to include('<div className="text-right">')
      # trailing actions header is non-sortable (a plain label, no toggleSort)
      expect(list).to include('<TableHead className="text-right">Actions</TableHead>')
    end

    it "types each cell per attribute kind, reading row.<attr> (AC1)", :aggregate_failures do
      # boolean → Badge "Yes"/"No"
      expect(list).to include('variant={row.published ? "default" : "secondary"}>')
      expect(list).to include('{row.published ? "Yes" : "No"}</Badge>')
      # integer → right-aligned numeric cell (inner div preserved from 10.2)
      expect(list).to include('<div className="text-right tabular-nums">{String(row.views ?? "")}</div>')
      # datetime → locale-formatted cell (inner span preserved from 10.2)
      expect(list).to include("new Date(String(row.published_at)).toLocaleString() : \"\"}</span>")
      # string/text → plain text cell (inner span preserved from 10.2)
      expect(list).to include("<span>{String(row.title ?? \"\")}</span>")
    end

    it "has a per-row actions cell: Edit link + delete trigger, collapsing under a breakpoint (AC3)",
       :aggregate_failures do
      # the actions column is a trailing, NON-sortable header/cell (no toggleSort)
      expect(list).to include('<TableHead className="text-right">Actions</TableHead>')
      # the actions cell delegates to an in-file RowActions component (row.<attr>, not row.original)
      expect(list).to include("<RowActions record={row} onDeleted={onDeleted} />")
      expect(list).to include("<a href={`/posts/${record.id}/edit`}>Edit</a>")
      # responsive overflow into a … DropdownMenu under `md` (controlled so the
      # delete item can close it before opening the dialog)
      expect(list).to include("md:hidden")
      expect(list).to include("md:flex")
      expect(list).to include("<DropdownMenu open={menuOpen} onOpenChange={setMenuOpen}>")
    end

    it "gates the table on the server-rendered `posts` rows and keeps FR100 contract (AC4)", :aggregate_failures do
      expect(list).to include("{sortedRows.length > 0 && (")
      expect(list).to include("export const __ruactContract = {")
      expect(list).to include('posts: "required"')
    end

    it "has a documented, prop-configurable empty state (AC4)", :aggregate_failures do
      expect(list).to include('emptyLabel = "No posts yet — create one."')
      expect(list).to include("{emptyLabel}")
    end

    it "carries NO table-engine markers anywhere in the output (AC1, AC5)", :aggregate_failures do
      expect(list).not_to include("@tanstack")
      expect(list).not_to include("@/components/ui/data-table")
      expect(list).not_to include("ColumnDef")
      expect(list).not_to include("<DataTable")
      expect(list).not_to include("row.getValue")
      expect(list).not_to include("row.original")
      expect(list).not_to include("toggleSorting")
      expect(list).not_to include("getIsSorted")
    end
  end

  describe "List wires the client-driven search query (Story 10.2 AC5)" do
    before { run_scaffold }

    let(:list) { read("app/javascript/components/PostList.tsx") }

    it "imports the resource-named search accessor + destroy + useQuery from the codegen module", :aggregate_failures do
      expect(list).to include(
        'import { searchPosts, destroyPost, useQuery } from "@/.ruact/server-functions"'
      )
    end

    it "drives the search box through useQuery(searchPosts, { q })", :aggregate_failures do
      expect(list).to include("useQuery<PostRow[]>(searching ? searchPosts : null, { q: q.trim() })")
      # while q is non-blank → query results; otherwise the server-rendered posts
      # (Story 10.4 applies a removed-ids tombstone so a delete drops a row in place).
      expect(list).to include("const source = searching ? (staleRows ? [] : searchData ?? initialRows) : initialRows;")
    end

    it "names the search accessor and the collection prop after a multi-word model", :aggregate_failures do
      run_scaffold(%w[BlogPost title:string])
      list = read("app/javascript/components/BlogPostList.tsx")
      expect(list).to include("import { searchBlogPosts, destroyBlogPost, useQuery }")
      expect(list).to include('props: { blogPosts: "required" }')
      expect(read("app/queries/blog_posts_query.rb")).to include("def search_blog_posts(q:)")
      expect(read("app/views/blog_posts/index.html.erb")).to include("<BlogPostList blogPosts={rows} />")
    end
  end

  describe "generated query class (Story 10.2 AC5)" do
    before { run_scaffold(%w[Post title:string body:text published:boolean views:integer]) }

    let(:query) { read("app/queries/posts_query.rb") }

    it "creates app/queries/posts_query.rb < ApplicationQuery with a search_posts(q:) method", :aggregate_failures do
      expect(query).to start_with("# frozen_string_literal: true")
      expect(query).to include("class PostsQuery < ApplicationQuery")
      expect(query).to include("def search_posts(q:)")
      expect(query).to include("def self.row(record)")
      expect(query).not_to include("as_row")
    end

    it "searches string/text columns only (AC5)", :aggregate_failures do
      # string (title) + text (body) are searchable; published/views are NOT in
      # the searched-columns list (they still appear in the row).
      expect(query).to include("columns = %w[title body]")
      expect(query).to include("LIKE :needle ESCAPE '!'")
    end

    it "escapes wildcards + quotes columns + binds the value", :aggregate_failures do
      expect(query).to include(%(Post.sanitize_sql_like(term.downcase, "!")))
      # reserved-word-safe column quoting, per-adapter
      expect(query).to include("Post.connection.quote_column_name(column)")
      expect(query).to include("ESCAPE '!'")
      expect(query).to include("needle: needle")
    end

    it "orders by the primary key (no timestamps assumption)" do
      expect(query).to include("scope.order(Post.arel_table[Post.primary_key].desc)")
      expect(query).not_to include("created_at")
    end

    it "blank q returns the whole collection (AC5)" do
      expect(query).to include("if term.empty?")
      expect(query).to include("Post.all")
    end

    it "renders syntactically valid Ruby (AC7)" do
      expect { RubyVM::InstructionSequence.compile(query) }.not_to raise_error
    end

    it "emits the query .rb in --javascript mode too (language-agnostic)", :aggregate_failures do
      run_scaffold(%w[Note body:text], javascript: true)
      expect(File).to exist(File.join(app_root, "app/queries/notes_query.rb"))
      expect(read("app/queries/notes_query.rb")).to include("class NotesQuery < ApplicationQuery")
    end

    it "returns all when idle / none when searched if no string/text column exists", :aggregate_failures do
      run_scaffold(%w[Tally count:integer flag:boolean])
      tally = read("app/queries/tallies_query.rb")
      # a text search can't match a non-text model → empty on non-blank, all when idle
      expect(tally).to include("term.empty? ? Tally.all : Tally.none")
      expect(tally).not_to include("LIKE")
      expect { RubyVM::InstructionSequence.compile(tally) }.not_to raise_error
    end
  end

  describe "ApplicationQuery base — created idempotently (Story 10.2 AC5)" do
    it "creates app/queries/application_query.rb < Ruact::Query when absent", :aggregate_failures do
      run_scaffold
      base = read("app/queries/application_query.rb")
      expect(base).to start_with("# frozen_string_literal: true")
      expect(base).to include("class ApplicationQuery < Ruact::Query")
    end

    it "does NOT clobber a customized ApplicationQuery on a second scaffold" do
      run_scaffold
      sentinel = "# frozen_string_literal: true\nclass ApplicationQuery < Ruact::Query\n  # HAND EDITED\nend\n"
      File.write(File.join(app_root, "app/queries/application_query.rb"), sentinel)

      run_scaffold(%w[Comment body:text])

      expect(read("app/queries/application_query.rb")).to eq(sentinel)
    end
  end

  describe "routes inject ruact_queries (Story 10.2 AC5)" do
    it "injects `ruact_queries PostsQuery` once, idempotently on re-run", :aggregate_failures do
      run_scaffold
      run_scaffold
      routes = read("config/routes.rb")
      expect(routes).to include("ruact_queries PostsQuery")
      expect(routes.scan("ruact_queries PostsQuery").size).to eq(1)
    end

    # A hand-written `ruact_queries PostsQuery, CommentsQuery` line already
    # mounts CommentsQuery; a second mount would draw its routes twice.
    it "does not mount a query already listed on a multi-class ruact_queries line" do
      File.write(File.join(app_root, "config/routes.rb"),
                 "Rails.application.routes.draw do\n  ruact_queries PostsQuery, CommentsQuery\nend\n")
      run_scaffold(%w[Comment body:text])

      expect(read("config/routes.rb").scan("CommentsQuery").size).to eq(1)
    end

    [
      "  ruact_queries Legacy::CommentsQuery\n",
      "  ruact_queries PostsQuery # CommentsQuery next\n",
      "  ruact_queries BlogCommentsQuery\n"
    ].each do |line|
      it "still mounts CommentsQuery next to #{line.strip.inspect}" do
        File.write(File.join(app_root, "config/routes.rb"), "Rails.application.routes.draw do\n#{line}end\n")
        run_scaffold(%w[Comment body:text])

        expect(read("config/routes.rb")).to match(/^\s*ruact_queries CommentsQuery$/)
      end
    end
  end

  # The List binds the resource-named prop to a fixed local, so a plural that
  # matches one of the List's own names, or one an ES module cannot declare,
  # still compiles (`{ rows = [] }` next to `const rows`, `{ arguments = [] }`).
  describe "collection prop names that clash with the List's own" do
    %w[Row Argument SearchDatum].each do |model|
      it "binds #{model}'s prop to initialRows", :aggregate_failures do
        run_scaffold(%W[#{model} name:string])
        prop = model.underscore.pluralize.camelize(:lower)
        list = read("app/javascript/components/#{model}List.tsx")

        expect(list).to include("  #{prop}: initialRows = [],")
        expect(list).not_to match(/^\s*#{prop} = \[\],/)
        expect(list).to include("searchData ?? initialRows) : initialRows;")
      end
    end
  end

  # Story 14.5 — re-pointed at --shadcn: under `--shadcn --javascript` the shadcn
  # `table` primitive survives, untyped. The agnostic --javascript List is in
  # :story_14_4.
  describe "--javascript List forfeits the TS-only markers (Story 10.2 AC6)" do
    before { run_scaffold(%w[Post title:string published:boolean], javascript: true, shadcn: true) }

    let(:list) { read("app/javascript/components/PostList.jsx") }

    it "drops the TS-only markers but keeps the table primitive + sort + search wiring", :aggregate_failures do
      expect(list).not_to include("type PostRow")
      expect(list).not_to include("__ruactContract")
      expect(list).to include("Generated with --javascript: plain JavaScript")
      # the sort state + comparator are untyped in .jsx (no generic annotations)
      expect(list).to include("const [sort, setSort] = useState(null);")
      expect(list).to include("const DATE_KEYS = new Set([]);")
      expect(list).to include("function compareRows(")
      expect(list).not_to include(": PostRow")
      expect(list).to include('return sort.dir === "desc" ? -result : result;')
      # the shadcn `table` primitive, NOT the DataTable recipe
      expect(list).to include('} from "@/components/ui/table"')
      expect(list).to include("<Table>")
      expect(list).to include("useQuery(searching ? searchPosts : null, { q: q.trim() })")
    end

    it "carries NO table-engine markers in the .jsx output either (AC5)", :aggregate_failures do
      expect(list).not_to include("@tanstack")
      expect(list).not_to include("@/components/ui/data-table")
      expect(list).not_to include("ColumnDef")
      expect(list).not_to include("<DataTable")
    end
  end

  # AC7 — the committed type-test fixture (type-checked by the JS job's
  # `npm run typecheck` against the ambient shadcn stubs) MUST stay
  # byte-identical to the generator's live output, or the typecheck proves
  # nothing. This canonical model exercises every column kind.
  # Story 14.5 — re-pointed at the --shadcn path: the byte-preserved shadcn
  # PostList fixture is asserted equal to the `--shadcn` live output (restored
  # from the 14.4 D4 skip). The agnostic fixture equality is in :story_14_4.
  describe "generated .tsx matches the isolated-typecheck fixture (Story 10.2 AC7)" do
    let(:fixture_path) { "vendor/javascript/vite-plugin-ruact/type-tests/scaffold/PostList.tsx" }

    it "PostList.tsx render stays byte-identical to the committed type-test fixture" do
      run_scaffold(%w[Post title:string body:text published:boolean views:integer published_at:datetime
                      author:references], shadcn: true)
      generated = read("app/javascript/components/PostList.tsx")
      fixture = File.read(File.expand_path("../../#{fixture_path}", __dir__))

      expect(generated).to eq(fixture),
                           "Generated PostList.tsx drifted from the type-test fixture. " \
                           "Regenerate it: rails g ruact:scaffold Post title:string body:text " \
                           "published:boolean views:integer published_at:datetime author:references " \
                           "→ copy app/javascript/components/PostList.tsx over #{fixture_path}, " \
                           "then re-run `npm run typecheck`."
    end
  end

  # ---------------------------------------------------------------------------
  # Story 10.3 — shadcn Form with controls mapped by attribute type.
  # ---------------------------------------------------------------------------

  # Story 14.5 — re-pointed at --shadcn: the shadcn Form control mapping is
  # restored from behind the flag. The agnostic control mapping is in :story_14_4.
  describe "Form maps each attribute type to its shadcn control (Story 10.3 AC1, AC2)" do
    before do
      run_scaffold(%w[Post title:string body:text published:boolean views:integer
                      published_on:date published_at:datetime author:references], shadcn: true)
    end

    let(:form) { read("app/javascript/components/PostForm.tsx") }

    it "imports the shadcn primitives the controls use", :aggregate_failures do
      expect(form).to include('import { Button } from "@/components/ui/button"')
      expect(form).to include('import { Label } from "@/components/ui/label"')
      expect(form).to include('import { Input } from "@/components/ui/input"')
      expect(form).to include('import { Textarea } from "@/components/ui/textarea"')
      expect(form).to include('import { Switch } from "@/components/ui/switch"')
      expect(form).to include('from "@/components/ui/select"')
    end

    it "renders string → <Input type=\"text\">", :aggregate_failures do
      expect(form).to include('<Label htmlFor="title">Title</Label>')
      expect(form).to match(/<Input\s+id="title"\s+type="text"/m)
    end

    it "renders text → <Textarea>", :aggregate_failures do
      expect(form).to include('<Label htmlFor="body">Body</Label>')
      expect(form).to match(/<Textarea\s+id="body"/m)
    end

    it "renders boolean → <Switch> with onCheckedChange", :aggregate_failures do
      expect(form).to match(/<Switch\s+id="published"/m)
      expect(form).to include("onCheckedChange={setPublished}")
    end

    it "renders integer/float/decimal → <Input type=\"number\">" do
      expect(form).to match(/<Input\s+id="views"\s+type="number"/m)
    end

    it "renders date → <Input type=\"date\"> (AC2 — native, wire format YYYY-MM-DD)" do
      expect(form).to match(/<Input\s+id="published_on"\s+type="date"/m)
    end

    it "renders datetime → <Input type=\"datetime-local\"> (AC2 — native, wire format YYYY-MM-DDTHH:MM)" do
      expect(form).to match(/<Input\s+id="published_at"\s+type="datetime-local"/m)
    end

    it "renders references → <Select> over the controller-provided options prop (AC6)", :aggregate_failures do
      expect(form).to include('<Label htmlFor="author_id">Author</Label>')
      expect(form).to include("onValueChange={setAuthorId}")
      expect(form).to include("{authorOptions.map((option) => (")
      expect(form).to include("<SelectItem key={option.id} value={String(option.id)}>")
    end

    it "wraps every field with a label + inline FR98 error from errorsFor(attr)", :aggregate_failures do
      %w[title body published views published_on published_at].each do |col|
        expect(form).to include(%(errorsFor("#{col}")))
      end
      # Issue #114 — a references field also reads the association's key.
      expect(form).to include('errorsFor("author_id", "author")')
      expect(form).to include('<p key={i} className="text-sm text-destructive">{message}</p>')
    end
  end

  describe "Form preserves the v2 server-driven contract (Story 10.3 AC3, AC4, AC5)" do
    before { run_scaffold(%w[Post title:string published:boolean author:references]) }

    let(:form) { read("app/javascript/components/PostForm.tsx") }

    it "imports ONLY the action accessors (no useQuery in the Form)", :aggregate_failures do
      expect(form).to include('import { createPost, updatePost } from "@/.ruact/server-functions"')
      expect(form).not_to include("useQuery")
    end

    it "keeps the controlled useState per attribute (string-valued, boolean via Boolean)", :aggregate_failures do
      expect(form).to include("const [title, setTitle] = useState(String(initial?.title ?? \"\"));")
      expect(form).to include("const [published, setPublished] = useState(Boolean(initial?.published ?? false));")
    end

    it "drives navigation SERVER-SIDE — no client URL building (AC5)", :aggregate_failures do
      # the redirect is followed by the accessor; the component never assigns a URL
      expect(form).not_to include("window.location.assign")
      expect(form).not_to include("window.location")
      expect(form).to include("? await updatePost({ id: initial.id, ...payload })")
      expect(form).to include(": await createPost(payload))")
    end

    it "surfaces FR98 keyed errors inline + a top-level base block (AC3)", :aggregate_failures do
      expect(form).to include("const [errors, setErrors] = useState<Record<string, string[]>>({});")
      expect(form).to include("if (result && result.errors) {")
      expect(form).to include('errorsFor("base").length > 0')
    end

    it "is typed (FR99 row) and carries the FR100 contract (initial optional) (AC4)", :aggregate_failures do
      expect(form).to include("type PostRow = {")
      expect(form).to include("export const __ruactContract")
      expect(form).to include('initial: "optional"')
      expect(form).to include("initial?: PostRow | null")
    end

    it "declares every references options prop in the FR100 contract (else 13.5 rejects the call site)" do
      # the new/edit views pass `authorOptions`; an undeclared prop fails preprocess
      expect(form).to include('authorOptions: "optional"')
    end

    # Story 14.5 — re-pointed at --shadcn: regenerate this describe's model under
    # `--shadcn` (force-overwriting the agnostic `before` output) so the shadcn
    # <Button> submit/cancel is asserted.
    it "submits through a shadcn <Button type=\"submit\"> and a <Button> Cancel link", :aggregate_failures do
      run_scaffold(%w[Post title:string published:boolean author:references], shadcn: true, force: true)
      expect(form).to include('<Button type="submit" disabled={saving}>')
      expect(form).to include('<Button variant="outline" asChild>')
    end
  end

  describe "Form imports only the primitives the model's controls need (Story 10.3)" do
    # Story 14.5 — re-pointed at --shadcn: the conditional-import predicates are a
    # shadcn concern, restored from behind the flag.
    it "a string-only model imports Input but not Textarea/Switch/Select", :aggregate_failures do
      run_scaffold(%w[Tag name:string], shadcn: true)
      form = read("app/javascript/components/TagForm.tsx")
      expect(form).to include('import { Input } from "@/components/ui/input"')
      expect(form).not_to include("@/components/ui/textarea")
      expect(form).not_to include("@/components/ui/switch")
      expect(form).not_to include("@/components/ui/select")
    end

    it "a reference-free model takes only the `initial` prop (no options prop)", :aggregate_failures do
      run_scaffold(%w[Tag name:string])
      form = read("app/javascript/components/TagForm.tsx")
      expect(form).to include("export function TagForm({ initial = null }")
      expect(form).to include('props: { initial: "optional" }')
      expect(form).not_to include("Options = []")
      expect(form).not_to include('Options: "optional"')
      expect(form).not_to include("Options?:")
    end
  end

  describe "references options sourcing — controller ivar → view prop (Story 10.3 AC6)" do
    before { run_scaffold(%w[Post title:string author:references category:references]) }

    it "loads a capped, labelled options ivar in new AND edit", :aggregate_failures do
      controller = read("app/controllers/posts_controller.rb")
      expect(controller).to include("@author_options = Author.limit(101).map")
      expect(controller).to include("@category_options = Category.limit(101).map")
      expect(controller).to include(%(record.try(:name) || record.try(:title) || record.to_s))
      # both new and edit set the ivar
      expect(controller.scan("@author_options = Author.limit(101)").size).to eq(2)
    end

    it "renders syntactically valid Ruby" do
      controller = read("app/controllers/posts_controller.rb")
      expect { RubyVM::InstructionSequence.compile(controller) }.not_to raise_error
    end

    it "passes the options ivar as a camelCase prop from new + edit views", :aggregate_failures do
      new_view = read("app/views/posts/new.html.erb")
      edit_view = read("app/views/posts/edit.html.erb")
      expect(new_view).to include("<PostForm authorOptions={author_options} categoryOptions={category_options} />")
      expect(edit_view).to include("authorOptions={author_options}")
      expect(edit_view).to include("categoryOptions={category_options}")
    end

    it "types the options prop on the Form signature (FR99)", :aggregate_failures do
      form = read("app/javascript/components/PostForm.tsx")
      expect(form).to include("authorOptions = []")
      expect(form).to include("authorOptions?: { id: number; label: string }[]")
    end

    # Issue #115 — the larger-table alternative is in the scaffold guide, named
    # once in the controller rather than at each select.
    it "points at the guide for a larger table, once, in the controller", :aggregate_failures do
      controller = read("app/controllers/posts_controller.rb")
      expect(controller.scan('"Choosing a reference" in the scaffold guide').size).to eq(1)
      expect(read("app/javascript/components/PostForm.tsx")).not_to include("combobox")
    end
  end

  # Story 14.5 — re-pointed at --shadcn: under `--shadcn --javascript` the shadcn
  # controls survive, untyped. The agnostic --javascript Form is in :story_14_4.
  describe "--javascript Form forfeits TS markers but keeps the shadcn controls (Story 10.3 AC7)" do
    before do
      run_scaffold(%w[Post title:string body:text published:boolean author:references],
                   javascript: true, shadcn: true)
    end

    let(:form) { read("app/javascript/components/PostForm.jsx") }

    it "drops type/__ruactContract but keeps the shadcn controls + behaviour", :aggregate_failures do
      expect(form).not_to include("__ruactContract")
      expect(form).not_to include("type PostRow")
      expect(form).not_to include(": FormEvent")
      expect(form).to include("Generated with --javascript: plain JavaScript")
      expect(form).to include('import { Input } from "@/components/ui/input"')
      expect(form).to include('import { Textarea } from "@/components/ui/textarea"')
      expect(form).to include('import { Switch } from "@/components/ui/switch"')
      expect(form).to include('from "@/components/ui/select"')
      expect(form).to include("onCheckedChange={setPublished}")
      expect(form).not_to include("window.location.assign")
    end

    it "still takes the options prop (untyped) for references", :aggregate_failures do
      expect(form).to include("authorOptions = []")
      expect(form).not_to include("{ id: number; label: string }[]")
    end
  end

  # AC8 — the committed Form fixture (type-checked by `npm run typecheck` against
  # the ambient shadcn stubs) MUST stay byte-identical to the generator's live
  # output. This canonical model exercises every shadcn control kind.
  # Story 14.5 — re-pointed at the --shadcn path: the byte-preserved shadcn
  # PostForm fixture is asserted equal to the `--shadcn` live output. The agnostic
  # fixture equality is in :story_14_4.
  describe "generated Form .tsx matches the isolated-typecheck fixture (Story 10.3 AC8)" do
    let(:fixture_path) { "vendor/javascript/vite-plugin-ruact/type-tests/scaffold/PostForm.tsx" }

    it "PostForm.tsx render stays byte-identical to the committed type-test fixture" do
      run_scaffold(%w[Post title:string body:text published:boolean views:integer
                      published_on:date published_at:datetime author:references], shadcn: true)
      generated = read("app/javascript/components/PostForm.tsx")
      fixture = File.read(File.expand_path("../../#{fixture_path}", __dir__))

      expect(generated).to eq(fixture),
                           "Generated PostForm.tsx drifted from the type-test fixture. " \
                           "Regenerate it: rails g ruact:scaffold Post title:string body:text " \
                           "published:boolean views:integer published_on:date published_at:datetime " \
                           "author:references → copy app/javascript/components/PostForm.tsx over " \
                           "#{fixture_path}, then re-run `npm run typecheck`."
    end
  end

  # ---------------------------------------------------------------------------
  # Story 10.4 — controlled shadcn AlertDialog delete + List rewiring.
  # ---------------------------------------------------------------------------

  # Story 14.5 — re-pointed at the --shadcn path: the controlled shadcn
  # AlertDialog is restored from behind the flag. The agnostic native <dialog> is
  # covered in :story_14_4.
  describe "DeleteDialog is a controlled shadcn AlertDialog (Story 10.4 AC1, AC3, AC4, AC6)" do
    before { run_scaffold(%w[Post title:string body:text published:boolean], shadcn: true) }

    let(:dialog) { read("app/javascript/components/PostDeleteDialog.tsx") }

    it "preserves the use-client directive on line 1" do
      expect(dialog).to start_with(%("use client";))
    end

    it "imports the shadcn AlertDialog parts from @/components/ui/alert-dialog (AC1, AC7)", :aggregate_failures do
      expect(dialog).to include('from "@/components/ui/alert-dialog"')
      %w[
        AlertDialog AlertDialogAction AlertDialogCancel AlertDialogContent
        AlertDialogDescription AlertDialogFooter AlertDialogHeader AlertDialogTitle
      ].each { |part| expect(dialog).to include(part) }
    end

    it "is a CONTROLLED dialog with the contract props (AC1)", :aggregate_failures do
      expect(dialog).to include("<AlertDialog open={open} onOpenChange={onOpenChange}>")
      expect(dialog).to include("open: boolean;")
      expect(dialog).to include("onOpenChange: (open: boolean) => void;")
      # Issue #115 — only the field the title reads.
      expect(dialog).to include("post: { title: string | null };")
      expect(dialog).not_to include("PostRow")
      expect(dialog).to include("onConfirm: () => Promise<{ ok: boolean; error?: string }>;")
    end

    it "shows the Delete \"<title>\"? copy + cannot-be-undone body (AC1)", :aggregate_failures do
      expect(dialog).to include('<AlertDialogTitle>Delete “{String(post.title ?? "")}”?</AlertDialogTitle>')
      expect(dialog).to include("This action cannot be undone.")
    end

    it "has Cancel (AlertDialogCancel, default focus) + Delete (AlertDialogAction, destructive) (AC1, AC4)",
       :aggregate_failures do
      expect(dialog).to include("<AlertDialogCancel disabled={submitting}>Cancel</AlertDialogCancel>")
      expect(dialog).to include("<AlertDialogAction")
      expect(dialog).to include("bg-destructive")
    end

    it "calls onConfirm and STAYS OPEN with an inline error on failure (AC3)", :aggregate_failures do
      expect(dialog).to include("const res = await onConfirm();")
      expect(dialog).to include('setError(res.error ?? "Could not delete this post")')
      expect(dialog).to include('{error && <p className="text-sm text-destructive">{error}</p>}')
      # preventDefault keeps Radix from auto-closing the dialog mid-async
      expect(dialog).to include("event.preventDefault();")
    end

    it "has NO Rails method=delete fallback and never builds a URL", :aggregate_failures do
      # no native form-method override fallback (a real attr would be quoted;
      # the doc comment's bare `method=delete` is not a live element attribute)
      expect(dialog).not_to include('method="')
      expect(dialog).not_to include("_method")
      expect(dialog).not_to include("<form")
      expect(dialog).not_to include("window.location")
    end

    it "retains the (inert) FR100 __ruactContract for uniformity (AC6)", :aggregate_failures do
      expect(dialog).to include("export const __ruactContract")
      expect(dialog).to include('post: "required"')
    end

    it "picks the first string display attribute (not hard-coded `title`) for the dialog heading" do
      # A model whose first string attribute is NOT named `title` proves the
      # display_attribute helper is not hard-coded.
      run_scaffold(%w[Widget label:string body:text], shadcn: true)
      widget = read("app/javascript/components/WidgetDeleteDialog.tsx")
      expect(widget).to include('Delete “{String(widget.label ?? "")}”?')
    end

    it "falls back to a text column, then to id, when no string attribute exists", :aggregate_failures do
      run_scaffold(%w[Note body:text], shadcn: true)
      expect(read("app/javascript/components/NoteDeleteDialog.tsx"))
        .to include('Delete “{String(note.body ?? "")}”?')

      run_scaffold(%w[Counter tally:integer], shadcn: true)
      expect(read("app/javascript/components/CounterDeleteDialog.tsx"))
        .to include('Delete “{String(counter.id ?? "")}”?')
    end
  end

  describe "List rewires the controlled dialog + in-list removal (Story 10.4 AC2, AC5)" do
    before { run_scaffold(%w[Post title:string body:text published:boolean views:integer]) }

    let(:list) { read("app/javascript/components/PostList.tsx") }

    it "imports the destroy accessor alongside the search wiring", :aggregate_failures do
      expect(list).to include('import { useState } from "react"')
      expect(list).to include("destroyPost")
    end

    it "drives a per-row controlled dialog via an in-file RowActions (own open state)", :aggregate_failures do
      expect(list).to include("function RowActions({ record, onDeleted }")
      expect(list).to include("const [open, setOpen] = useState(false);")
      expect(list).to include("<PostDeleteDialog")
      expect(list).to include("open={open}")
      expect(list).to include("onOpenChange={setOpen}")
      expect(list).to include("post={record}")
      expect(list).to include("onConfirm={onConfirm}")
    end

    it "checks the { ok: true } / redirect success shape before removing the row (AC2)", :aggregate_failures do
      expect(list).to include("await destroyPost({ id: record.id });")
      expect(list).to include("if (deleteSucceeded(result)) {")
      expect(list).to include("onDeleted(record.id);")
      # success shape helper: in-list { ok: true } or the redirect-followed null
      expect(list).to include("function deleteSucceeded(result: unknown): boolean")
      expect(list).to include("if (result === null) return true;")
      expect(list).to include(").ok === true")
    end

    it "removes the row via a removed-ids tombstone applied to the displayed source (AC2, AC5)",
       :aggregate_failures do
      expect(list).to include("const [removedIds, setRemovedIds] = useState<number[]>([]);")
      expect(list).to include("setRemovedIds((current) => (current.includes(id) ? current : [...current, id]));")
      # the tombstone filters WHICHEVER source is shown — search results included
      expect(list).to include("const source = searching ? (staleRows ? [] : searchData ?? initialRows) : initialRows;")
      expect(list).to include("source.filter((row) => !removedIds.includes(row.id))")
    end

    it "keeps the dialog OPEN with the structured-error message on failure (AC3)", :aggregate_failures do
      expect(list).to include("return { ok: false, error: deleteErrorMessage(error) };")
      expect(list).to include("function deleteErrorMessage(error: unknown): string | undefined")
    end

    # Story 14.5 — re-pointed at --shadcn: regenerate this describe's model under
    # `--shadcn` (force-overwriting the agnostic `before` output) so the
    # responsive shadcn DropdownMenu overflow is asserted.
    it "drives the trigger from BOTH layouts (inline ≥ md + overflow menu < md) (AC5)", :aggregate_failures do
      run_scaffold(%w[Post title:string body:text published:boolean views:integer], shadcn: true, force: true)
      expect(list).to include("onClick={() => setOpen(true)}")
      expect(list).to include("md:flex")
      expect(list).to include("md:hidden")
      # the overflow menu is controlled so the item closes it before opening the dialog
      expect(list).to include("<DropdownMenu open={menuOpen} onOpenChange={setMenuOpen}>")
      expect(list).to include("event.preventDefault();")
      expect(list).to include("setMenuOpen(false);")
      expect(list).to include("setOpen(true);")
    end

    it "shows the empty state from the displayed rows (so deleting the last row empties) (AC5)",
       :aggregate_failures do
      expect(list).to include("!searching && rows.length === 0")
    end

    it "PRESERVES the 10.2 search + FR99/FR100 + empty state (no regression)", :aggregate_failures do
      expect(list).to include(
        'import { searchPosts, destroyPost, useQuery } from "@/.ruact/server-functions"'
      )
      expect(list).to include("export const __ruactContract = {")
      expect(list).to include('posts: "required"')
      expect(list).to include("type PostRow = {")
      expect(list).to include("useQuery<PostRow[]>(searching ? searchPosts : null, { q: q.trim() })")
      expect(list).to include('emptyLabel = "No posts yet — create one."')
    end
  end

  describe "controller #destroy aligns to the in-list { ok: true } default (Story 10.4 AC2, AC3)" do
    before { run_scaffold(%w[Post title:string published:boolean]) }

    let(:controller) { read("app/controllers/posts_controller.rb") }

    it "sets @ok = true; @id with no live redirect, using destroy! (AC3)", :aggregate_failures do
      expect(controller).to match(/def destroy.*post\.destroy!.*@ok = true.*@id = post\.id/m)
      # the redirect alternative is present only as a commented opt-in
      expect(controller).to include("# redirect_to posts_url")
    end

    it "does NOT live-redirect from destroy", :aggregate_failures do
      destroy_body = controller[/def destroy.*?\n  end/m]
      expect(destroy_body).not_to match(/^\s*redirect_to /)
    end

    it "does NOT hand-roll a rescue (gem structured-error middleware owns failure) (AC3)" do
      destroy_body = controller[/def destroy.*?\n  end/m]
      expect(destroy_body).not_to include("rescue")
    end

    it "renders syntactically valid Ruby" do
      expect { RubyVM::InstructionSequence.compile(controller) }.not_to raise_error
    end
  end

  # Story 14.5 — re-pointed at --shadcn: under `--shadcn --javascript` the
  # AlertDialog survives, untyped. The agnostic --javascript dialog is in
  # :story_14_4.
  describe "--javascript DeleteDialog forfeits TS markers but keeps the AlertDialog (Story 10.4 AC6)" do
    before { run_scaffold(%w[Post title:string published:boolean], javascript: true, shadcn: true) }

    let(:dialog) { read("app/javascript/components/PostDeleteDialog.jsx") }

    it "drops type/__ruactContract/TS prop types but keeps the controlled AlertDialog", :aggregate_failures do
      expect(dialog).not_to include("__ruactContract")
      expect(dialog).not_to include("type PostRow")
      expect(dialog).not_to include("Promise<{ ok")
      expect(dialog).to include("Generated with --javascript: plain JavaScript")
      expect(dialog).to include('from "@/components/ui/alert-dialog"')
      expect(dialog).to include("const res = await onConfirm();")
    end
  end

  # AC7 — the committed DeleteDialog fixture (type-checked by `npm run typecheck`
  # against the ambient @/components/ui/alert-dialog stub) MUST stay byte-identical
  # to the generator's live output. Uses the SAME model as the PostList fixture so
  # their `PostRow` shapes line up when PostList imports ./PostDeleteDialog.
  # Story 14.5 — re-pointed at the --shadcn path: the byte-preserved shadcn
  # PostDeleteDialog fixture is asserted equal to the `--shadcn` live output. The
  # agnostic fixture equality is in :story_14_4.
  describe "generated DeleteDialog .tsx matches the isolated-typecheck fixture (Story 10.4 AC7)" do
    let(:fixture_path) { "vendor/javascript/vite-plugin-ruact/type-tests/scaffold/PostDeleteDialog.tsx" }

    it "PostDeleteDialog.tsx render stays byte-identical to the committed type-test fixture" do
      run_scaffold(%w[Post title:string body:text published:boolean views:integer published_at:datetime
                      author:references], shadcn: true)
      generated = read("app/javascript/components/PostDeleteDialog.tsx")
      fixture = File.read(File.expand_path("../../#{fixture_path}", __dir__))

      expect(generated).to eq(fixture),
                           "Generated PostDeleteDialog.tsx drifted from the type-test fixture. " \
                           "Regenerate it: rails g ruact:scaffold Post title:string body:text " \
                           "published:boolean views:integer published_at:datetime author:references " \
                           "→ copy app/javascript/components/PostDeleteDialog.tsx over #{fixture_path}, " \
                           "then re-run `npm run typecheck`."
    end
  end

  describe "unknown attribute type fails clearly before writing (AC4)" do
    # Enforced at construction (parse_attributes!) so it fires BEFORE Rails'
    # GeneratedAttribute — whose own unknown-type error neither lists ruact's
    # types nor points at the docs (and reaches for a DB once AR is loaded).
    it "raises Thor::Error listing the supported types + docs pointer", :aggregate_failures do
      expect { build(%w[Foo bar:custom_unknown_type]) }.to raise_error(Thor::Error) do |error|
        expect(error.message).to include("bar:custom_unknown_type")
        expect(error.message).to include("string, text, integer, float, decimal, boolean, date, datetime, references")
        expect(error.message).to include("https://ruact.dev/docs/api/scaffold.html#attribute-types")
      end
    end

    it "writes no partial output when the type is unknown" do
      begin
        build(%w[Foo bar:custom_unknown_type])
      rescue Thor::Error
        # expected — construction aborts before any file is written
      end
      expect(File).not_to exist(File.join(app_root, "app/controllers/foos_controller.rb"))
    end
  end

  describe "edge cases (Codex review round 1)" do
    it "fails loud on a namespaced resource rather than emit broken output" do
      expect { build(%w[Admin::Post title:string]) }.to raise_error(Thor::Error, /namespaced resources/)
    end

    it "coerces date/datetime/decimal row values to their wire+control type", :aggregate_failures do
      run_scaffold(%w[Event name:string starts_at:datetime on:date price:decimal])
      index = read("app/queries/events_query.rb")
      # datetime → datetime-local-valid string (no seconds/offset)
      expect(index).to include('starts_at&.strftime("%Y-%m-%dT%H:%M")')
      # date → YYYY-MM-DD
      expect(index).to include("on&.iso8601")
      # decimal (BigDecimal serializes as a string) → number, matching ts:number
      expect(index).to include("price&.to_f")
      # a scalar string column is NOT wrapped
      expect(index).to include("name: record.name,")
    end

    it "renders inline errors for a boolean field too" do
      run_scaffold(%w[Post title:string published:boolean])
      form = read("app/javascript/components/PostForm.tsx")
      expect(form).to include('errorsFor("published")')
    end

    it "addresses a references column as <name>_id in the (nullable) row type" do
      run_scaffold(%w[Comment body:text author:references])
      list = read("app/javascript/components/CommentList.tsx")
      # FR99 wire union: attribute columns are nullable; the PK id is not.
      expect(list).to include("author_id: number | null")
      expect(list).to include("id: number;")
    end
  end

  describe "idempotent / non-destructive re-run (AC5)" do
    it "injects `resources :posts` only once across re-runs" do
      run_scaffold
      run_scaffold
      expect(read("config/routes.rb").scan("resources :posts").size).to eq(1)
    end

    # The overlay TEMPLATE files that are not force-pinned (views/components/the
    # query) still honor Thor's --skip/--force on re-run. (The controller and the
    # RSpec smoke spec force-overwrite by design — Story 14.3 D2/D4 — covered in
    # the :story_14_3 block below, except that --skip keeps ones that were there
    # before the run — Issue #110.) Exercised here on the index view.
    it "does NOT silently overwrite an existing overlay-template file when skipped" do
      run_scaffold
      sentinel = "<%# HAND EDITED — do not clobber %>\n"
      File.write(File.join(app_root, "app/views/posts/index.html.erb"), sentinel)

      gen = build(%w[Post title:string body:text published:boolean], skip: true)
      silently { gen.create_views }

      expect(read("app/views/posts/index.html.erb")).to eq(sentinel)
    end

    it "overwrites an overlay-template file only when --force is given" do
      run_scaffold
      File.write(File.join(app_root, "app/views/posts/index.html.erb"), "<%# stale %>\n")

      gen = build(%w[Post title:string body:text published:boolean], force: true)
      silently { gen.create_views }

      expect(read("app/views/posts/index.html.erb")).to include("<PostList posts={rows} />")
    end
  end

  describe "generated smoke spec content (AC6)" do
    before { run_scaffold }

    let(:spec_file) { read("spec/requests/posts_spec.rb") }

    it "is a request spec exercising the v2 contract", :aggregate_failures do
      expect(spec_file).to include("type: :request")
      expect(spec_file).to include(%("Accept" => "application/json"))
      expect(spec_file).to include("change(Post, :count)")
      expect(spec_file).to include("errors")
      expect(spec_file).to start_with("# frozen_string_literal: true")
    end
  end

  # ---------------------------------------------------------------------------
  # Story 10.5 — shadcn dependency pre-flight: detect (complete / missing /
  # partial), guide (copy-pasteable `npx shadcn` commands, never auto-run),
  # validate the installed shadcn major against `shadcn_compatible_versions`.
  # Fixture-driven (no network — the real `npx shadcn` install is Story 10.7).
  # ---------------------------------------------------------------------------
  # Story 14.5 (FR103b, D1/D4) — the shadcn pre-flight is RE-PROMOTED to a Thor
  # command, now `--shadcn`-GATED: `check_shadcn_setup` runs the byte-preserved
  # ShadcnPreflight detection / guidance / abort only under `--shadcn` (the
  # default, agnostic path no-ops it — proven in :story_14_4 / :story_14_5). This
  # whole Story 10.5 block re-points at the `--shadcn` path via a local `build`
  # override that opts every gen in (so `check_shadcn_setup` actually runs the
  # pre-flight); each example body is otherwise the Epic 10 assertion, restored.
  # The two in-file BANNER examples — neutralized in 14.4 because the agnostic
  # templates carry no banner — are un-skipped here: under `--shadcn`,
  # `create_components` renders the shadcn templates whose banner reappears.
  describe "shadcn dependency pre-flight (Story 10.5)", :story_10_5 do
    # Story 14.5 — opt every build in this block into the `--shadcn` path so the
    # re-promoted `check_shadcn_setup` runs the pre-flight (without the flag it is
    # a no-op). The read-only helpers (`required_shadcn_components`,
    # `missing_shadcn_message`, `installed_shadcn_major`, …) are flag-independent,
    # so they behave identically — only `check_shadcn_setup`'s gate is restored.
    def build(args, options = {})
      super(args, { shadcn: true }.merge(options))
    end

    # The default model exercises input (string), textarea (text), switch
    # (boolean). The add-list is DERIVED from the generator, so these fixtures
    # never drift from the emitted import set.
    let(:default_args) { %w[Post title:string body:text published:boolean] }
    let(:full_required) { build(default_args).required_shadcn_components }

    def capture_stdout
      original = $stdout
      $stdout = StringIO.new
      yield
      $stdout.string
    ensure
      $stdout = original
    end

    def write_components_json
      File.write(File.join(app_root, "components.json"), %({ "style": "default" }\n))
    end

    def write_ui_components(names)
      ui = File.join(app_root, "app/javascript/components/ui")
      FileUtils.mkdir_p(ui)
      names.each { |name| File.write(File.join(ui, "#{name}.tsx"), "export const stub = {};\n") }
    end

    def write_package_json(sections)
      File.write(File.join(app_root, "package.json"), JSON.generate(sections))
    end

    # Runs the FULL generator including the pre-flight as the first step.
    def run_full_scaffold(args = default_args, options = {})
      gen = build(args, options)
      silently do
        gen.check_shadcn_setup
        gen.create_controller
        gen.add_resource_route
        gen.create_queries
        gen.add_query_route
        gen.create_views
        gen.create_components
        gen.create_smoke_spec
      end
      gen
    end

    describe "add-list derivation (AC1, AC7)" do
      it "derives the full add-list from the templates' own predicates (no hardcoded drift)" do
        full = build(%w[Post title:string body:text published:boolean author:references])
               .required_shadcn_components
        expect(full).to eq(%w[button input textarea switch select label badge table alert-dialog dropdown-menu])
      end

      it "drops the conditional input-family a model does not use" do
        minimal = build(%w[Tag name:string]).required_shadcn_components
        expect(minimal).to eq(%w[button input label badge table alert-dialog dropdown-menu])
      end

      # `ruact:install --shadcn` runs before any resource exists, so it prints
      # the SUPERSET constant instead of this per-resource list. If a template
      # ever imports a primitive the constant does not carry, the printed
      # `npx shadcn add` line would be short one component and the scaffold
      # would fail its own pre-flight — so pin the relationship.
      it "keeps the per-resource list a subset of the superset install prints" do
        superset = described_class::ShadcnPreflight::ALL_SHADCN_COMPONENTS
        richest  = build(%w[Post title:string body:text published:boolean author:references])
                   .required_shadcn_components

        expect(richest).to all(be_in(superset))
        expect(superset).to match_array(richest)
      end

      it "maps each component to its app/javascript/components/ui/<name>.tsx file" do
        gen = build(default_args)
        expect(gen.shadcn_component_file("table").to_s)
          .to end_with("app/javascript/components/ui/table.tsx")
      end
    end

    describe "complete setup → reuse, proceed (AC1)" do
      before do
        write_components_json
        write_ui_components(full_required)
        write_package_json({ "devDependencies" => { "shadcn" => "^2.1.0" } })
      end

      it "proceeds and writes the scaffold without aborting" do
        expect { run_full_scaffold }.not_to raise_error
        expect(File).to exist(File.join(app_root, "app/controllers/posts_controller.rb"))
      end

      it "reuses the existing ui/* files (creates no duplicate, leaves them untouched)" do
        run_full_scaffold
        # The generator imports ui/* but never writes them — the stub content is intact.
        expect(read("app/javascript/components/ui/button.tsx")).to eq("export const stub = {};\n")
      end

      it "emits .tsx components carrying the FR99/FR100 markers (unchanged, no banner)", :aggregate_failures do
        run_full_scaffold
        list = read("app/javascript/components/PostList.tsx")
        expect(list).to include("export const __ruactContract")
        expect(list).not_to include("--skip-shadcn-check")
      end
    end

    describe "missing setup → print init + add, abort, write nothing (AC2)" do
      it "raises Thor::Error with the init + single add <full list> sequence", :aggregate_failures do
        gen = build(default_args)
        silently do
          expect { gen.check_shadcn_setup }.to raise_error(Thor::Error) do |error|
            expect(error.message).to include("npx shadcn@latest init --base radix")
            expect(error.message)
              .to include("npx shadcn@latest add button input textarea switch label badge " \
                          "table alert-dialog dropdown-menu")
            expect(error.message).to include("--skip-shadcn-check")
          end
        end
      end

      it "includes label, badge, AND table in the add-list (corrects the epic's stale list)", :aggregate_failures do
        gen = build(default_args)
        message = gen.missing_shadcn_message
        expect(message).to include("label")
        expect(message).to include("badge")
        expect(message).to include("table")
      end

      it "writes NO scaffold file (no partial state)", :aggregate_failures do
        gen = build(default_args)
        silently { expect { gen.check_shadcn_setup }.to raise_error(Thor::Error) }
        %w[
          app/controllers/posts_controller.rb
          app/javascript/components/PostList.tsx
          app/queries/posts_query.rb
          spec/requests/posts_spec.rb
        ].each { |path| expect(File).not_to exist(File.join(app_root, path)) }
        # the route line is never injected either
        expect(read("config/routes.rb")).not_to include("resources :posts")
      end

      it "treats a present ui/ dir WITHOUT components.json as missing — init + FULL add, never a bare add",
         :aggregate_failures do
        # Regression (Codex R1): a config-less app with ui/* files present must
        # route to the init+full-add guidance, not a `:partial` with an empty add.
        write_ui_components(full_required)
        gen = build(default_args)
        silently do
          expect { gen.check_shadcn_setup }.to raise_error(Thor::Error) do |error|
            expect(error.message).to include("npx shadcn@latest init")
            expect(error.message)
              .to include("npx shadcn@latest add button input textarea switch label badge " \
                          "table alert-dialog dropdown-menu")
            expect(error.message).not_to match(/add\s*$/) # no bare/empty `add` line
          end
        end
      end
    end

    describe "partial setup → list exactly the missing + targeted add, abort (AC4)" do
      before do
        write_components_json
        # everything present EXCEPT badge + table
        write_ui_components(full_required - %w[badge table])
      end

      it "lists exactly the missing components and the targeted add command", :aggregate_failures do
        gen = build(default_args)
        silently do
          expect { gen.check_shadcn_setup }.to raise_error(Thor::Error) do |error|
            expect(error.message).to include("badge, table")
            expect(error.message).to include("npx shadcn@latest add badge table")
            # a partial setup does NOT re-run init
            expect(error.message).not_to include("npx shadcn@latest init")
            expect(error.message).not_to include("button input")
          end
        end
      end

      it "does NOT auto-run any npx/npm command and writes nothing", :aggregate_failures do
        gen = build(default_args)
        silently { expect { gen.check_shadcn_setup }.to raise_error(Thor::Error) }
        expect(File).not_to exist(File.join(app_root, "app/controllers/posts_controller.rb"))
      end
    end

    describe "--skip-shadcn-check → write anyway with an in-file banner (AC3)" do
      it "writes the scaffold despite a missing setup", :aggregate_failures do
        expect { run_full_scaffold(default_args, skip_shadcn_check: true) }.not_to raise_error
        expect(File).to exist(File.join(app_root, "app/controllers/posts_controller.rb"))
      end

      # Story 14.5 — under `--shadcn` (this block's build override) the shadcn
      # templates render, so `--skip-shadcn-check` re-surfaces the in-file banner.
      it "emits a prominent banner in each component naming the unresolved imports + the fix", :aggregate_failures do
        run_full_scaffold(default_args, skip_shadcn_check: true)
        %w[PostList PostForm PostDeleteDialog].each do |name|
          component = read("app/javascript/components/#{name}.tsx")
          expect(component).to include("--skip-shadcn-check")
          expect(component).to include("@/components/ui/*")
          expect(component).to include("npx shadcn@latest add")
        end
      end

      it "does NOT emit the banner when the setup is complete (byte-stable default path)", :aggregate_failures do
        write_components_json
        write_ui_components(full_required)
        run_full_scaffold(default_args, skip_shadcn_check: true)
        expect(read("app/javascript/components/PostList.tsx")).not_to include("--skip-shadcn-check")
      end

      # Story 14.5 — re-pointed at the `--shadcn` path (this block's build override).
      it "the banner never prints a bare add when ui/ files exist but components.json is absent" do
        # Regression (Codex R1): state is :missing (no config) → missing list is
        # empty → the banner falls back to the FULL required add-list.
        write_ui_components(full_required)
        run_full_scaffold(default_args, skip_shadcn_check: true)
        expect(read("app/javascript/components/PostList.tsx"))
          .to include("npx shadcn@latest add button input textarea switch label badge " \
                      "table alert-dialog dropdown-menu")
      end
    end

    describe "version-compat validation against shadcn_compatible_versions (AC6, AC8)" do
      before do
        write_components_json
        write_ui_components(full_required)
      end

      it "does NOT warn when the installed major is in the compatible list (v2)", :aggregate_failures do
        write_package_json({ "devDependencies" => { "shadcn" => "^2.1.0" } })
        output = capture_stdout { build(default_args).check_shadcn_setup }
        expect(output).not_to include("not regression-tested")
      end

      it "does NOT warn for a prior compatible major (v1)", :aggregate_failures do
        write_package_json({ "dependencies" => { "shadcn" => "1.0.4" } })
        output = capture_stdout { build(default_args).check_shadcn_setup }
        expect(output).not_to include("not regression-tested")
      end

      it "WARNS (does not abort) when the installed major is outside the list", :aggregate_failures do
        write_package_json({ "dependencies" => { "shadcn" => "^3.0.0" } })
        output = capture_stdout { build(default_args).check_shadcn_setup }
        expect(output).to include("shadcn v3 is not regression-tested")
        expect(output).to include("tested majors: 1, 2, 4")
        expect(output).to include("https://ruact.dev/docs/guides/shadcn-ui.html")
        # the override points to the Ruact.configure block, NOT the freeze-blocked
        # direct mutation of Ruact.config (Codex R1)
        expect(output).to include("Ruact.configure { |c| c.shadcn_compatible_versions")
        expect(output).not_to include("set Ruact.config.shadcn_compatible_versions")
        # a warning, never a hard stop — the scaffold still writes
        expect { run_full_scaffold }.not_to raise_error
        expect(File).to exist(File.join(app_root, "app/controllers/posts_controller.rb"))
      end

      it "WARNS for the legacy shadcn-ui 0.x package name (out of range)" do
        write_package_json({ "devDependencies" => { "shadcn-ui" => "^0.8.0" } })
        output = capture_stdout { build(default_args).check_shadcn_setup }
        expect(output).to include("shadcn v0 is not regression-tested")
      end

      it "emits a SOFT NOTE (not a warning) when the version cannot be determined (npx)", :aggregate_failures do
        # no package.json — shadcn was run via npx, no pin
        output = capture_stdout { build(default_args).check_shadcn_setup }
        expect(output).to include("could not determine the installed shadcn version")
        expect(output).not_to include("not regression-tested")
      end

      it "reads the major best-effort from both deps and devDeps (≥2 majors at the detection level)",
         :aggregate_failures do
        write_package_json({ "dependencies" => { "shadcn" => "^2.3.0" } })
        expect(build(default_args).installed_shadcn_major).to eq(2)
        write_package_json({ "devDependencies" => { "shadcn-ui" => "1.9.0" } })
        expect(build(default_args).installed_shadcn_major).to eq(1)
        File.write(File.join(app_root, "package.json"), "{ not valid json")
        expect(build(default_args).installed_shadcn_major).to be_nil
      end

      it "honors a custom Ruact.config.shadcn_compatible_versions override" do
        Ruact.configure { |c| c.shadcn_compatible_versions = [1, 2, 3] }
        write_package_json({ "dependencies" => { "shadcn" => "^3.0.0" } })
        output = capture_stdout { build(default_args).check_shadcn_setup }
        expect(output).not_to include("not regression-tested")
      end
    end

    describe "dep-free invariant — never @tanstack / data-table in printed guidance (AC7)" do
      it "the missing-setup guidance contains neither @tanstack nor data-table", :aggregate_failures do
        gen = build(%w[Post title:string body:text published:boolean author:references])
        expect(gen.missing_shadcn_message).not_to include("@tanstack")
        expect(gen.missing_shadcn_message).not_to include("data-table")
      end

      it "the partial-setup guidance contains neither @tanstack nor data-table", :aggregate_failures do
        write_components_json
        write_ui_components([])
        gen = build(%w[Post title:string body:text published:boolean author:references])
        expect(gen.partial_shadcn_message).not_to include("@tanstack")
        expect(gen.partial_shadcn_message).not_to include("data-table")
      end
    end
  end

  # ---------------------------------------------------------------------------
  # Story 14.3 (FR102) — the scaffold delegates model + migration + the
  # `resources` route + host-framework test stubs to Rails' own public
  # `resource` generator, THEN overlays the ruact layer. These specs STUB the
  # `invoke_rails_resource` seam: a bare `Dir.mktmpdir` is not a booted Rails
  # app (no `config.generators` hooks, no ActiveRecord migration machinery), so
  # a real `invoke "resource"` cannot run here — exactly as Story 14.1 stubs
  # `run_npm_install`. The REAL end-to-end delegation (real model/migration/test
  # files on disk, then `rails db:migrate`, then a live CRUD round-trip) is
  # proven by Story 14.6's clean-room Docker E2E, not by these unit specs.
  # ---------------------------------------------------------------------------
  describe "delegates to Rails `resource`, then overlays (Story 14.3 — FR102)", :story_14_3 do
    describe "the delegation seam (AC1, AC5)" do
      it "invokes invoke_rails_resource exactly once with the resource name + raw field:type args" do
        gen = build(%w[Post title:string body:text published:boolean])
        allow(gen).to receive(:invoke_rails_resource)

        silently { gen.generate_rails_resource }

        expect(gen).to have_received(:invoke_rails_resource)
          .with("Post", "title:string", "body:text", "published:boolean").once
      end

      it "passes the RAW field:type strings through, not reconstructed view-models (modifiers survive)" do
        # `title:string{80}` / `author:references{polymorphic}` carry modifiers
        # (column limit, polymorphic ref) that ruact's ScaffoldAttribute
        # view-models DROP (`scaffold_attributes` strips everything after `{`).
        # The seam must receive the args VERBATIM so Rails parses the correct
        # migration columns — asserting the `{...}` payload reaches the seam is
        # what makes this non-vacuous (a reconstruct-from-view-models regression
        # would surface here as the bare `title:string` / `author:references`).
        gen = build(%w[Post title:string{80} author:references{polymorphic}])
        allow(gen).to receive(:invoke_rails_resource)

        silently { gen.generate_rails_resource }

        expect(gen).to have_received(:invoke_rails_resource)
          .with("Post", "title:string{80}", "author:references{polymorphic}")
      end

      it "delegates through the PUBLIC resource generator surface (Thor invoke), no private API", :aggregate_failures do
        gen = build(%w[Post title:string])
        allow(gen).to receive(:invoke)

        gen.send(:invoke_rails_resource, "Post", "title:string")

        expect(gen).to have_received(:invoke).with("resource", %w[Post title:string])
      end
    end

    describe "ordering — delegation runs BEFORE the overlay (AC1, AC5)" do
      # Thor runs public command methods in SOURCE definition order, so the
      # delegation winning-by-precedence reduces to a source-line assertion
      # (mirrors install_generator_spec's npm-step ordering check).
      it "defines generate_rails_resource before every overlay task", :aggregate_failures do
        line = ->(name) { described_class.instance_method(name).source_location.last }
        %i[create_controller add_resource_route create_queries create_views
           create_components create_smoke_spec create_controller_test].each do |overlay|
          expect(line.call(:generate_rails_resource)).to be < line.call(overlay),
                                                         "expected generate_rails_resource before #{overlay}"
        end
      end

      it "runs the delegation before the overlay controller write at call time" do
        gen = build(%w[Post title:string body:text published:boolean])
        order = []
        allow(gen).to receive(:invoke_rails_resource) { order << :resource }
        allow(gen).to receive(:template) { order << :controller }

        silently do
          gen.generate_rails_resource
          gen.create_controller
        end

        expect(order).to eq(%i[resource controller])
      end

      # Story 14.5 (D1) — `check_shadcn_setup` is RE-PROMOTED to a Thor command
      # declared FIRST (before the delegation), so under `--shadcn` a missing-setup
      # abort precedes the delegation (zero partial state). On the default path it
      # no-ops (its `return unless shadcn?` guard).
      it "is declared before generate_rails_resource so a --shadcn missing-setup abort prevents delegation" do
        line = ->(name) { described_class.instance_method(name).source_location.last }
        expect(line.call(:check_shadcn_setup)).to be < line.call(:generate_rails_resource)
      end
    end

    describe "controller overlay force-overwrites resource's bare controller (AC4, D2)" do
      it "writes the v2 controller with force, beating an existing bare controller — no prompt", :aggregate_failures do
        run_scaffold # seeds an existing controller on disk
        File.write(File.join(app_root, "app/controllers/posts_controller.rb"),
                   "class PostsController < ApplicationController\nend\n") # resource's bare shape

        gen = build(%w[Post title:string body:text published:boolean]) # no --force flag
        silently { gen.create_controller }

        controller = read("app/controllers/posts_controller.rb")
        expect(controller).to include("include Ruact::Server")
        expect(controller).to include("def post_params")
      end
    end

    describe "route + query mount reconciliation (AC4, D3)" do
      it "keeps exactly one resources :posts line (guard no-ops on the drawn line)" do
        # Simulate resource having already drawn the route, then run the overlay.
        File.write(File.join(app_root, "config/routes.rb"),
                   "Rails.application.routes.draw do\n  resources :posts\nend\n")
        gen = build(%w[Post title:string body:text published:boolean])
        silently do
          gen.add_resource_route
          gen.add_query_route
        end
        routes = read("config/routes.rb")
        expect(routes.scan("resources :posts").size).to eq(1)
        expect(routes).to include("ruact_queries PostsQuery")
      end
    end

    describe "request-spec template drops the manual `rails g model` prerequisite (AC3)" do
      before { run_scaffold }

      let(:spec_file) { read("spec/requests/posts_spec.rb") }

      it "no longer instructs the developer to rails generate model / db:migrate by hand", :aggregate_failures do
        expect(spec_file).not_to include("rails generate model")
        expect(spec_file).not_to include("rails g model")
        expect(spec_file).not_to match(/^\s*#\s*rails db:migrate/)
      end

      it "needs only a migration and a built client, as its comment says" do
        expect(spec_file).to include("They need rspec-rails, `bin/rails db:migrate`, and a built client")
      end
    end

    describe "smoke spec is framework-gated (AC2, D4)" do
      it "emits ruact's RSpec smoke spec when the host framework is RSpec" do
        gen = build(%w[Post title:string body:text published:boolean])
        allow(gen).to receive(:host_test_framework).and_return(:rspec)
        silently { gen.create_smoke_spec }
        expect(File).to exist(File.join(app_root, "spec/requests/posts_spec.rb"))
      end

      it "does NOT write the RSpec smoke spec under a Minitest host (no broken rails_helper file)",
         :aggregate_failures do
        gen = build(%w[Post title:string body:text published:boolean])
        allow(gen).to receive(:host_test_framework).and_return(:test_unit)
        silently { gen.create_smoke_spec }
        expect(File).not_to exist(File.join(app_root, "spec/requests/posts_spec.rb"))
      end

      it "defaults to emitting when the framework is undeterminable (no booted app — the unit harness)" do
        gen = build(%w[Post title:string body:text published:boolean])
        allow(gen).to receive(:host_test_framework).and_return(nil)
        silently { gen.create_smoke_spec }
        expect(File).to exist(File.join(app_root, "spec/requests/posts_spec.rb"))
      end

      it "force-overwrites a same-path RSpec request stub (single request spec — AC4)" do
        # Simulate resource's RSpec request stub already at ruact's path.
        FileUtils.mkdir_p(File.join(app_root, "spec/requests"))
        File.write(File.join(app_root, "spec/requests/posts_spec.rb"),
                   "# resource's empty stub\nRSpec.describe \"Posts\", type: :request do\nend\n")
        gen = build(%w[Post title:string body:text published:boolean]) # no --force flag
        silently { gen.create_smoke_spec }
        spec_file = read("spec/requests/posts_spec.rb")
        expect(spec_file).to include(%("Accept" => "application/json"))
        expect(spec_file).not_to include("resource's empty stub")
      end
    end
  end

  # ---------------------------------------------------------------------------
  # Story 14.4 (FR103) — the DEFAULT scaffold emits design-system-AGNOSTIC
  # components (plain native HTML, Rails-default CSS, no shadcn/ui, no Tailwind)
  # and the mandatory shadcn pre-flight no longer aborts the default path. The
  # shadcn machinery (ShadcnPreflight, --skip-shadcn-check, the shadcn templates,
  # the 10.x shadcn coverage) is preserved DORMANT for Story 14.5's --shadcn
  # opt-in. These specs are the gem CI gate (AC5/AC7).
  # ---------------------------------------------------------------------------
  describe "agnostic default components + no mandatory pre-flight (Story 14.4 — FR103)", :story_14_4 do
    # The canonical model exercises every control kind (text, textarea, checkbox,
    # number, date, datetime, references → native <select>). It is also the model
    # the committed agnostic type-test fixtures are generated from.
    let(:canonical) do
      %w[Post title:string body:text published:boolean views:integer
         published_on:date published_at:datetime author:references]
    end

    describe "AC1/AC3 — fresh app, no shadcn → completes, no pre-flight command, no abort" do
      # Story 14.5 (D1) — 14.5 re-promoted `check_shadcn_setup` to a Thor command,
      # so the 14.4 de-registration assertion is necessarily inverted. The 14.4
      # CONTRACT it guarded — the default path runs no pre-flight and never aborts —
      # is preserved by the command's `return unless shadcn?` runtime guard (proven
      # here by the no-raise no-flag invocation) rather than by de-registration.
      it "runs no pre-flight / never aborts on the default path (the --shadcn-gated command no-ops)",
         :aggregate_failures do
        expect { silently { build(%w[Post title:string]).check_shadcn_setup } }.not_to raise_error
        expect(described_class.commands).to have_key("create_components")
        expect(described_class.commands).to have_key("generate_rails_resource")
        expect(build(%w[Post title:string]).respond_to?(:check_shadcn_setup)).to be(true)
      end

      it "preserves the dormant ShadcnPreflight machinery + --skip-shadcn-check option (D3)", :aggregate_failures do
        # The pre-flight helpers stay mixed in (read-only, never invoked); the
        # bypass option stays declared. Story 14.5 re-gates them behind --shadcn.
        gen = build(%w[Post title:string])
        expect(gen).to respond_to(:run_shadcn_preflight!)
        expect(gen).to respond_to(:required_shadcn_components)
        expect(described_class.class_options).to have_key(:skip_shadcn_check)
      end

      it "scaffolds a fresh app with NO components.json / ui/* present — no abort, all three components written",
         :aggregate_failures do
        # The before-hook tmpdir has only config/routes.rb — no shadcn anywhere.
        expect { run_scaffold(canonical) }.not_to raise_error
        %w[PostList PostForm PostDeleteDialog].each do |name|
          expect(File).to exist(File.join(app_root, "app/javascript/components/#{name}.tsx"))
        end
      end
    end

    describe "AC1/AC5 — the default output imports NO @/components/ui path (grep gate)" do
      before { run_scaffold(canonical) }

      it "none of the three rendered component bodies references @/components/ui or Tailwind utilities",
         :aggregate_failures do
        %w[PostList PostForm PostDeleteDialog].each do |name|
          body = read("app/javascript/components/#{name}.tsx")
          expect(body).not_to include("@/components/ui"),
                              "#{name}.tsx still imports a shadcn @/components/ui path"
          # no shadcn primitive elements leak into the agnostic markup
          expect(body).not_to include("<Table>")
          expect(body).not_to include("<Switch")
          expect(body).not_to include("<AlertDialog")
          expect(body).not_to include("<DropdownMenu")
          # no Tailwind utility classes (Tailwind is absent in a bare rails new app)
          expect(body).not_to include('className="')
        end
      end

      it "List uses a native <table> + native search/sort/actions, keeping the data flow (AC2)",
         :aggregate_failures do
        list = read("app/javascript/components/PostList.tsx")
        # native table primitives, not shadcn
        expect(list).to include("<table>")
        expect(list).to include("<thead>")
        expect(list).to include("<tbody>")
        # the data flow is preserved verbatim: server-functions imports + useQuery
        expect(list).to include(
          'import { searchPosts, destroyPost, useQuery } from "@/.ruact/server-functions"'
        )
        expect(list).to include("useQuery<PostRow[]>(searching ? searchPosts : null, { q: q.trim() })")
        expect(list).to include("function compareRows(")
        # per-row Edit link + native Delete button driving the controlled dialog
        expect(list).to include("<a href={`/posts/${record.id}/edit`}>Edit</a>")
        expect(list).to include('<button type="button" onClick={() => setOpen(true)}>')
        expect(list).to include("<PostDeleteDialog")
        # boolean cell → plain "Yes"/"No" text (no <Badge>)
        expect(list).to include('<td>{row.published ? "Yes" : "No"}</td>')
        expect(list).not_to include("<Badge")
      end

      it "Form binds every attribute type to a native control with inline FR98 errors (AC2)",
         :aggregate_failures do
        form = read("app/javascript/components/PostForm.tsx")
        expect(form).to match(/<input\s+id="title"\s+type="text"/m)
        expect(form).to match(/<textarea\s+id="body"/m)
        expect(form).to include('type="checkbox"')
        expect(form).to include("onChange={(e) => setPublished(e.target.checked)}")
        expect(form).to match(/<input\s+id="views"\s+type="number"/m)
        expect(form).to match(/<input\s+id="published_on"\s+type="date"/m)
        expect(form).to match(/<input\s+id="published_at"\s+type="datetime-local"/m)
        # references → native <select> over the controller-provided options prop
        expect(form).to include("<select")
        expect(form).to include("{authorOptions.map((option) => (")
        expect(form).to include("<option key={option.id} value={String(option.id)}>")
        # the FR98 keyed errors round-trip is preserved
        expect(form).to include("const [errors, setErrors] = useState<Record<string, string[]>>({});")
        %w[title body published views].each do |col|
          expect(form).to include(%(errorsFor("#{col}")))
        end
        # Issue #114 — a references field also reads the association's key.
        expect(form).to include('errorsFor("author_id", "author")')
      end

      it "DeleteDialog is a controlled native <dialog> preserving the { ok, error? } contract (AC2)",
         :aggregate_failures do
        dialog = read("app/javascript/components/PostDeleteDialog.tsx")
        expect(dialog).to include("<dialog ref={dialogRef}")
        expect(dialog).to include("node.showModal();")
        expect(dialog).to include("node.close();")
        # the controlled contract survives unchanged
        expect(dialog).to include("open: boolean;")
        expect(dialog).to include("onOpenChange: (open: boolean) => void;")
        expect(dialog).to include("onConfirm: () => Promise<{ ok: boolean; error?: string }>;")
        expect(dialog).to include("const res = await onConfirm();")
        expect(dialog).to include('setError(res.error ?? "Could not delete this post")')
        # the title copy + cannot-be-undone body, on native elements
        expect(dialog).to include('<h2>Delete “{String(post.title ?? "")}”?</h2>')
        expect(dialog).to include("This action cannot be undone.")
        # no native <form method="dialog"> (would race onConfirm); buttons only
        expect(dialog).not_to include("<form")
        expect(dialog).not_to include('method="')
      end
    end

    describe "AC4 — FR99/FR100 preserved in the agnostic .tsx; --javascript stays untyped .jsx" do
      it "the typed .tsx carries type <Model>Row + __ruactContract on all three", :aggregate_failures do
        run_scaffold(canonical)
        %w[PostList PostForm PostDeleteDialog].each do |name|
          body = read("app/javascript/components/#{name}.tsx")
          expect(body).to start_with(%("use client";))
          expect(body).to include("type PostRow = {") unless name == "PostDeleteDialog"
          expect(body).to include("export const __ruactContract")
        end
        expect(read("app/javascript/components/PostDeleteDialog.tsx")).to include("post: { title: string | null };")
        # the contract prop sets, exactly as the shadcn variants declared
        expect(read("app/javascript/components/PostList.tsx")).to include('posts: "required"')
        expect(read("app/javascript/components/PostForm.tsx")).to include('initial: "optional"')
        expect(read("app/javascript/components/PostDeleteDialog.tsx")).to include('post: "required"')
      end

      it "--javascript strips the FR99 type + FR100 contract and emits the forfeits banner", :aggregate_failures do
        run_scaffold(%w[Post title:string body:text published:boolean author:references], javascript: true)
        %w[PostList PostForm PostDeleteDialog].each do |name|
          expect(File).to exist(File.join(app_root, "app/javascript/components/#{name}.jsx"))
          expect(File).not_to exist(File.join(app_root, "app/javascript/components/#{name}.tsx"))
          body = read("app/javascript/components/#{name}.jsx")
          expect(body).not_to include("__ruactContract")
          expect(body).not_to include("type PostRow")
          expect(body).to include("Generated with --javascript: plain JavaScript")
          # still agnostic — no shadcn even in .jsx
          expect(body).not_to include("@/components/ui")
        end
      end
    end

    describe "AC5 — the agnostic fixtures stay byte-identical to the generator's live output" do
      # The committed fixtures under type-tests/scaffold/agnostic/ are what
      # `npm run typecheck` type-checks against the agnostic ambient stub (NO
      # @/components/ui module). If the generator drifts, the typecheck would be
      # proving stale code — so assert byte-equality, mirroring the 10.x pattern.
      %w[PostList PostForm PostDeleteDialog].each do |name|
        it "#{name}.tsx render stays byte-identical to the committed agnostic fixture" do
          run_scaffold(canonical)
          generated = read("app/javascript/components/#{name}.tsx")
          fixture_path = "vendor/javascript/vite-plugin-ruact/type-tests/scaffold/agnostic/#{name}.tsx"
          fixture = File.read(File.expand_path("../../#{fixture_path}", __dir__))

          expect(generated).to eq(fixture),
                               "Generated #{name}.tsx drifted from the agnostic type-test fixture. " \
                               "Regenerate it: rails g ruact:scaffold Post title:string body:text " \
                               "published:boolean views:integer published_on:date published_at:datetime " \
                               "author:references → copy app/javascript/components/#{name}.tsx over " \
                               "#{fixture_path}, then re-run `npm run typecheck`."
        end
      end
    end
  end

  # ---------------------------------------------------------------------------
  # Story 14.5 (FR103b) — `--shadcn` is the explicit opt-in to the Epic 10 shadcn
  # design system. It flips ONLY the component templates + re-activates the
  # dependency pre-flight; everything else (controller, route, query, views,
  # smoke spec) is identical to the agnostic default. This block proves the FLAG
  # MATRIX orthogonally to the re-pointed Epic 10 coverage above: the
  # @/components/ui grep in BOTH directions, the FR99/FR100 preservation +
  # --javascript forfeit under --shadcn, and the --shadcn-gated pre-flight
  # abort (vs the no-abort default).
  # ---------------------------------------------------------------------------
  describe "shadcn is opt-in via --shadcn (Story 14.5 — FR103b)", :story_14_5 do
    let(:canonical) do
      %w[Post title:string body:text published:boolean views:integer
         published_on:date published_at:datetime author:references]
    end

    describe "AC1/AC4 — --shadcn emits the Epic 10 shadcn components (imports @/components/ui)" do
      before { run_scaffold(canonical, shadcn: true) }

      it "all three --shadcn components import @/components/ui (inverse of the agnostic grep)",
         :aggregate_failures do
        %w[PostList PostForm PostDeleteDialog].each do |name|
          body = read("app/javascript/components/#{name}.tsx")
          expect(body).to include("@/components/ui"), "#{name}.tsx (--shadcn) should import @/components/ui"
        end
      end

      it "carries the shadcn primitive markers (Table / form controls / AlertDialog)", :aggregate_failures do
        list = read("app/javascript/components/PostList.tsx")
        form = read("app/javascript/components/PostForm.tsx")
        dialog = read("app/javascript/components/PostDeleteDialog.tsx")
        expect(list).to include("<Table>")
        expect(list).to include('from "@/components/ui/table"')
        expect(form).to include('import { Input } from "@/components/ui/input"')
        expect(form).to include('import { Switch } from "@/components/ui/switch"')
        expect(dialog).to include('from "@/components/ui/alert-dialog"')
        expect(dialog).to include("<AlertDialog ")
      end
    end

    describe "AC2 — the no-flag default stays agnostic (regression guard)" do
      before { run_scaffold(canonical) }

      it "none of the default components import @/components/ui", :aggregate_failures do
        %w[PostList PostForm PostDeleteDialog].each do |name|
          body = read("app/javascript/components/#{name}.tsx")
          expect(body).not_to include("@/components/ui"), "#{name}.tsx (default) must stay agnostic"
        end
      end
    end

    describe "AC5 — FR99/FR100 preserved under --shadcn .tsx; --shadcn --javascript forfeits both" do
      it "the --shadcn .tsx carries type <Model>Row + __ruactContract on all three", :aggregate_failures do
        run_scaffold(canonical, shadcn: true)
        %w[PostList PostForm PostDeleteDialog].each do |name|
          body = read("app/javascript/components/#{name}.tsx")
          expect(body).to include("type PostRow = {") unless name == "PostDeleteDialog"
          expect(body).to include("export const __ruactContract")
        end
      end

      it "--shadcn --javascript emits untyped .jsx shadcn output (no type/contract, forfeits banner)",
         :aggregate_failures do
        run_scaffold(%w[Post title:string body:text published:boolean author:references],
                     shadcn: true, javascript: true)
        %w[PostList PostForm PostDeleteDialog].each do |name|
          expect(File).to exist(File.join(app_root, "app/javascript/components/#{name}.jsx"))
          expect(File).not_to exist(File.join(app_root, "app/javascript/components/#{name}.tsx"))
          body = read("app/javascript/components/#{name}.jsx")
          expect(body).not_to include("type PostRow")
          expect(body).not_to include("__ruactContract")
          expect(body).to include("Generated with --javascript: plain JavaScript")
          # still shadcn even untyped
          expect(body).to include("@/components/ui")
        end
      end
    end

    describe "AC3 — the pre-flight runs ONLY under --shadcn (abort vs no-op)" do
      it "aborts under --shadcn on a fresh app with no components.json (zero partial state)", :aggregate_failures do
        gen = build(%w[Post title:string body:text published:boolean], shadcn: true)
        silently do
          expect { gen.check_shadcn_setup }.to raise_error(Thor::Error, %r{shadcn/ui is not set up})
        end
        # the abort precedes any write
        expect(File).not_to exist(File.join(app_root, "app/javascript/components/PostList.tsx"))
      end

      it "the default (no-flag) path never aborts on the same fresh app", :aggregate_failures do
        gen = build(%w[Post title:string body:text published:boolean])
        expect { silently { gen.check_shadcn_setup } }.not_to raise_error
        expect { silently { run_scaffold(%w[Post title:string body:text published:boolean]) } }.not_to raise_error
      end

      it "--shadcn --skip-shadcn-check writes the shadcn components anyway, with the in-file banner",
         :aggregate_failures do
        # create_components renders the shadcn templates; shadcn_missing? (skip +
        # incomplete setup) re-surfaces the banner.
        run_scaffold(%w[Post title:string body:text published:boolean], shadcn: true, skip_shadcn_check: true)
        %w[PostList PostForm PostDeleteDialog].each do |name|
          component = read("app/javascript/components/#{name}.tsx")
          expect(component).to include("--skip-shadcn-check")
          expect(component).to include("@/components/ui/*")
          expect(component).to include("npx shadcn@latest add")
        end
      end
    end
  end

  # ---------------------------------------------------------------------------
  # Issue #117 — under a Minitest host the scaffold writes a controller test
  # that runs as generated: index, create and destroy, on the fixtures the
  # delegated `resource` generator writes. The run in a real app (every type,
  # `references`, Rails 8.1) is spec/browser/clean_build/run; these specs pin
  # the template, the framework gate and the pre-existing-file rule.
  # ---------------------------------------------------------------------------
  describe "Minitest controller test (Issue #117)", :story_21_117 do
    let(:test_path) { "test/controllers/posts_controller_test.rb" }
    let(:every_type) do
      %w[Post title:string body:text published:boolean views:integer ratio:float price:decimal
         published_on:date published_at:datetime author:references]
    end

    def minitest_gen(args = %w[Post title:string body:text], options = {}, framework: :test_unit)
      gen = build(args, options)
      allow(gen).to receive(:host_test_framework).and_return(framework)
      gen
    end

    def write_test_file(content)
      FileUtils.mkdir_p(File.join(app_root, "test/controllers"))
      File.write(File.join(app_root, test_path), content)
    end

    describe "the generated test (REQ-01..REQ-05, INV-1)" do
      let(:test_file) do
        gen = minitest_gen
        silently { gen.create_controller_test }
        read(test_path)
      end

      it "is a Minitest integration test on the fixtures, with no RSpec", :aggregate_failures do
        expect(test_file).to start_with(%(require "test_helper"\n))
        expect(test_file).to include("class PostsControllerTest < ActionDispatch::IntegrationTest")
        expect(test_file).to include("@post = posts(:one)")
        expect(test_file).not_to match(%r{rspec|rails_helper|describe|expect\(|ruact/testing}i)
        expect { RubyVM::InstructionSequence.compile(test_file) }.not_to raise_error
      end

      it "asserts the index renders PostList with a fixture's value", :aggregate_failures do
        index = test_file[/test "should get index" do.*?\n  end/m]
        expect(index).to include("get posts_url")
        expect(index).to include("assert_response :success")
        expect(index).to include(%(response.body.include?("PostList")))
        expect(index).to include("response.body.include?(@post.title)")
      end

      it "asserts create grows the count and answers $redirect to the new record", :aggregate_failures do
        create = test_file[/test "should create post" do.*?\n  end/m]
        expect(create).to include(%(assert_difference("Post.count") do))
        expect(create).to include("post posts_url, params: { title: @post.title, body: @post.body }, " \
                                  "headers: JSON_REQUEST")
        # Not `Post.last`: under UUID keys it can be a fixture.
        expect(create).to include("existing = Post.ids")
        expect(create).to include("created = Post.where.not(id: existing).sole")
        expect(create).to include(%(assert_equal post_path(created), response.parsed_body["$redirect"]))
        expect(create).not_to include("Post.last")
        expect(test_file).to include(%(JSON_REQUEST = { "Accept" => "application/json" }.freeze))
      end

      it "asserts destroy drops the count, on a copy no fixture references", :aggregate_failures do
        destroy = test_file[/test "should destroy post" do.*?\n  end/m]
        expect(destroy).to include("copy = @post.dup")
        expect(destroy).to include("copy.save!")
        expect(destroy).to include(%(assert_difference("Post.count", -1) do))
        expect(destroy).to include("delete post_url(copy), headers: JSON_REQUEST")
        expect(destroy).not_to include("post_url(@post)")
      end
    end

    it "sends every supported type, a reference by its _id column (REQ-06, REQ-07)" do
      gen = minitest_gen(every_type)
      silently { gen.create_controller_test }
      expect(read(test_path)).to include(
        "params: { title: @post.title, body: @post.body, published: @post.published, views: @post.views, " \
        "ratio: @post.ratio, price: @post.price, published_on: @post.published_on, " \
        "published_at: @post.published_at, author_id: @post.author_id }"
      )
    end

    it "looks for a text value when there is no string, and for none without either (REQ-03)", :aggregate_failures do
      gen = minitest_gen(%w[Post body:text views:integer])
      silently { gen.create_controller_test }
      expect(read(test_path)).to include("response.body.include?(@post.body)")

      FileUtils.rm_rf(File.join(app_root, "test"))
      gen = minitest_gen(%w[Post views:integer published:boolean])
      silently { gen.create_controller_test }
      expect(read(test_path)).not_to include("response.body.include?(@post.")
      expect(read(test_path)).to include(%(response.body.include?("PostList")))
    end

    it "looks for no `type` value: Rails writes a blank one in the fixtures (REQ-03)", :aggregate_failures do
      gen = minitest_gen(%w[Vehicle type:string name:string])
      silently { gen.create_controller_test }
      vehicle_test = read("test/controllers/vehicles_controller_test.rb")
      expect(vehicle_test).to include("response.body.include?(@vehicle.name)")
      expect(vehicle_test).not_to include("@vehicle.type)")

      gen = minitest_gen(%w[Gadget type:string wheels:integer])
      silently { gen.create_controller_test }
      gadget_test = read("test/controllers/gadgets_controller_test.rb")
      expect(gadget_test).not_to include("response.body.include?(@gadget.")
      expect(gadget_test).to include(%(response.body.include?("GadgetList")))
    end

    it "uses the fixture accessor of a singular table name" do
      gen = minitest_gen(%w[Article title:string])
      allow(gen).to receive(:pluralize_table_names?).and_return(false)
      silently { gen.create_controller_test }
      expect(read("test/controllers/articles_controller_test.rb")).to include("@article = article(:one)")
    end

    it "posts empty params for a resource with no attributes" do
      gen = minitest_gen(%w[Post])
      silently { gen.create_controller_test }
      expect(read(test_path)).to include("post posts_url, params: {}, headers: JSON_REQUEST")
    end

    it "is written for a `minitest` host too" do
      gen = minitest_gen(framework: :minitest)
      silently { gen.create_controller_test }
      expect(File).to exist(File.join(app_root, test_path))
    end

    describe "the empty test `resource` writes, and a file that was there before (REQ-08)" do
      it "replaces the stub `resource` wrote in this run, without asking", :aggregate_failures do
        gen = minitest_gen # built before the run: no test file yet
        write_test_file(%(require "test_helper"\n\nclass PostsControllerTest < ActionDispatch::IntegrationTest\nend\n))
        allow(gen.shell).to receive(:file_collision)

        silently { gen.create_controller_test }

        expect(gen.shell).not_to have_received(:file_collision)
        expect(read(test_path)).to include("JSON_REQUEST")
      end

      it "asks before replacing a hand-written test, and keeps it on a no", :aggregate_failures do
        write_test_file("# hand-written\n")
        gen = minitest_gen
        allow(gen.shell).to receive(:file_collision).and_return(false)

        silently { gen.create_controller_test }

        expect(gen.shell).to have_received(:file_collision).once
        expect(read(test_path)).to eq("# hand-written\n")
      end

      it "keeps a hand-written test under --skip, without asking", :aggregate_failures do
        write_test_file("# hand-written\n")
        gen = minitest_gen(%w[Post title:string body:text], { skip: true })
        allow(gen.shell).to receive(:file_collision)

        silently { gen.create_controller_test }

        expect(gen.shell).not_to have_received(:file_collision)
        expect(read(test_path)).to eq("# hand-written\n")
      end

      it "replaces a hand-written test under --force" do
        write_test_file("# hand-written\n")
        gen = minitest_gen(%w[Post title:string body:text], { force: true })

        silently { gen.create_controller_test }

        expect(read(test_path)).to include("JSON_REQUEST")
      end
    end

    describe "other test frameworks (REQ-09)" do
      def produced_files(framework)
        FileUtils.rm_rf(Dir.glob(File.join(app_root, "*")) - [File.join(app_root, "config")])
        File.write(File.join(app_root, "config/routes.rb"), "Rails.application.routes.draw do\nend\n")
        gen = minitest_gen(%w[Post title:string body:text], framework: framework)
        silently do
          gen.create_controller
          gen.add_resource_route
          gen.create_queries
          gen.add_query_route
          gen.create_views
          gen.create_components
          gen.create_smoke_spec
          gen.create_controller_test
        end
        Dir.glob("**/*", base: app_root).select { |f| File.file?(File.join(app_root, f)) }.sort
      end

      it "writes no Minitest file for RSpec, and the same files as with no framework", :aggregate_failures do
        rspec = produced_files(:rspec)
        expect(rspec).not_to include(test_path)
        expect(rspec).to include("spec/requests/posts_spec.rb")
        expect(produced_files(nil)).to eq(rspec)
      end

      it "writes neither test when the framework is configured off (`test_framework false`)", :aggregate_failures do
        rspec = produced_files(:rspec)
        expect { produced_files(false) }.not_to raise_error
        expect(produced_files(false)).to eq(rspec - ["spec/requests/posts_spec.rb"])
      end

      it "leaves a test/ folder alone under RSpec" do
        write_test_file("# hand-written\n")
        gen = minitest_gen(framework: :rspec)
        silently { gen.create_controller_test }
        expect(read(test_path)).to eq("# hand-written\n")
      end

      it "differs from RSpec, under test_unit, only by the controller test replacing the request spec" do
        rspec = produced_files(:rspec)
        expect(produced_files(:test_unit)).to eq((rspec - ["spec/requests/posts_spec.rb"] + [test_path]).sort)
      end
    end
  end

  # ---------------------------------------------------------------------------
  # Issue #110 — a request that fails gives the form back. The call rejects (no
  # response, a non-2xx, an unreadable 2xx); the form re-enables, keeps the
  # draft, logs the raw error and says whether the record may already be saved.
  # The browser check (spec/browser/clean_build) drives both variants.
  # ---------------------------------------------------------------------------
  describe "a failed save gives the form back (Issue #110)", :story_22_110 do
    def form_for(args, options)
      run_scaffold(args, options)
      read("app/javascript/components/#{args.first}Form.#{options[:javascript] ? 'jsx' : 'tsx'}")
    end

    def handler(form)
      form[/async function handleSubmit.*?\n  }\n/m]
    end

    [{}, { shadcn: true }].product([{}, { javascript: true }]).each do |design, language|
      flags = (design.keys + language.keys).join(" and ")
      context "with #{flags.empty? ? 'the defaults' : flags}" do
        let(:form) { form_for(%w[Post title:string body:text], design.merge(language)) }

        it "re-enables the form whatever the call does, and clears the last message first", :aggregate_failures do
          body = handler(form)
          expect(body).to match(/__setFailure\(null\);.*try \{.*await createPost.*\} catch \(error\) \{/m)
          expect(body).to match(/\} finally \{\n\s*setSaving\(false\);\n\s*\}/)
          expect(body.scan("setSaving(false)").size).to eq(1)
        end

        it "keeps the draft and does not send the request again on its own", :aggregate_failures do
          failed = handler(form)[/catch \(error\) \{.*?\}/m]
          expect(failed).to include("globalThis.console.error(error);")
          expect(failed).to include("__setFailure(__saveFailure(error, initial != null));")
          expect(failed).not_to match(/set(Title|Body)\(/)
          expect(form).not_to include("setTimeout")
          expect(form.scan("await createPost(").size).to eq(1)
        end

        it "tells an unknown outcome (no status, 408, 5xx) from a rejected request", :aggregate_failures do
          expect(form).to include("if (status !== null && status !== 408 && status < 500) {")
          expect(form).to include("The server rejected the request (status ${status}).")
          expect(form).to include('"The server did not confirm the save"')
          expect(form).to include('const what = editing ? "your changes" : "the post";')
        end

        it "shows the message as an alert, linking a create to the index", :aggregate_failures do
          expect(form).to include('<p role="alert"')
          expect(form).to include("{__failure.mayBeSaved && initial == null && (")
          # In a new tab: the router leaves a `target="_blank"` link alone, so
          # following it does not unmount the form and its draft.
          expect(form).to match(%r{<a href="/posts" target="_blank" rel="noopener"[^>]*>list of posts</a>})
          expect(form).to include("(it opens in a new tab) before you submit again")
        end

        it "reports a 2xx that is not JSON (a proxy's page) as an unconfirmed save", :aggregate_failures do
          body = handler(form)
          expect(body).to match(/if \(typeof result === "string"\) \{\n\s*throw new Error\(/)
          expect(body.index('typeof result === "string"')).to be < body.index("result.errors")
        end

        it "types the failure only in TypeScript" do
          if language[:javascript]
            expect(form).not_to match(/SaveFailure|: unknown|as \{ status/)
          else
            expect(form).to include("type SaveFailure = { message: string; mayBeSaved: boolean };")
          end
        end
      end
    end

    it "names a multi-word resource and its index in the message", :aggregate_failures do
      form = form_for(%w[BlogPost title:string], {})
      expect(form).to include('"the blog post"')
      expect(form).to include('<a href="/blog_posts" target="_blank" rel="noopener">list of blog posts</a>')
    end

    # A column becomes a camelCase state variable (`save_failure` → `saveFailure`),
    # so the form's own names carry an underscore no column can produce, and the
    # console is read from `globalThis`.
    it "keeps its own names clear of every column's state variable", :aggregate_failures do
      form = form_for(%w[Post failure:string save_failure:string console:string], {})
      expect(form).to include("const [failure, setFailure] = useState(")
      expect(form).to include("const [saveFailure, setSaveFailure] = useState(")
      expect(form).to include("const [console, setConsole] = useState(")
      expect(form).to include("const [__failure, __setFailure] = useState")
      expect(form).to include("function __saveFailure(")
      expect(form).to include("globalThis.console.error(error);")
      expect(form).not_to match(/(?<![.\w])console\.error/)
      expect(form).to include("__setFailure(__saveFailure(error, initial != null));")
    end
  end

  # ---------------------------------------------------------------------------
  # Issue #114 — a validation message is tied to its field. Each field's
  # messages sit in one element (`<column>-error`) on a line of their own; the
  # control is `aria-invalid` while it has messages and described by them; a
  # references field also shows what Rails reports on the association. The
  # browser check (spec/browser/clean_build) reads Chromium's accessibility tree.
  # ---------------------------------------------------------------------------
  describe "a validation message is tied to its field (Issue #114)", :story_22_114 do
    def form_for(args, options)
      run_scaffold(args, options)
      read("app/javascript/components/#{args.first}Form.#{options[:javascript] ? 'jsx' : 'tsx'}")
    end

    # Each column's id and the keys of the errors map its field shows.
    def error_keys
      {
        "title" => '"title"', "body" => '"body"', "published" => '"published"', "views" => '"views"',
        "author_id" => '"author_id", "author"'
      }
    end

    [{}, { shadcn: true }].product([{}, { javascript: true }]).each do |design, language|
      flags = (design.keys + language.keys).join(" and ")
      context "with #{flags.empty? ? 'the defaults' : flags}" do
        let(:form) do
          form_for(%w[Post title:string body:text published:boolean views:integer author:references],
                   design.merge(language))
        end

        it "marks every control invalid while it has messages, and describes it by them", :aggregate_failures do
          error_keys.each do |column, keys|
            expect(form).to include("aria-invalid={errorsFor(#{keys}).length > 0}")
            expect(form).to include(
              %(aria-describedby={errorsFor(#{keys}).length > 0 ? "#{column}-error" : undefined})
            )
            messages = /\{errorsFor\(#{Regexp.escape(keys)}\)\.length > 0 && \(\n\s*<\w+ id="#{column}-error"/
            expect(form).to match(messages)
          end
          expect(form.scan("aria-invalid=").size).to eq(5)
        end

        it "shows what Rails reports on the association at a references field", :aggregate_failures do
          expect(form.scan('errorsFor("author_id", "author")').size).to eq(4)
          expect(form).not_to include('errorsFor("author_id")')
          expect(form).not_to include('errorsFor("author")')
        end

        it "reads several keys of the errors map, in order, and only the map's own" do
          typed = language[:javascript] ? "" : ": string[]"
          expect(form).to include(<<-TSX)
  const errorsFor = (...attrs#{typed}) =>
    attrs.flatMap((attr) => (Object.prototype.hasOwnProperty.call(errors, attr) ? errors[attr] : []));
          TSX
        end

        it "keeps each label's text to the label alone", :aggregate_failures do
          label = design[:shadcn] ? "Label" : "label"
          expect(form).to include(%(<#{label} htmlFor="title">Title</#{label}>))
          expect(form).to include(%(<#{label} htmlFor="author_id">Author</#{label}>))
        end

        if design[:shadcn]
          it "puts the messages in a block below the control" do
            expect(form).to include(<<-TSX)
          <div id="title-error" className="space-y-1">
            {errorsFor("title").map((message, i) => (
              <p key={i} className="text-sm text-destructive">{message}</p>
            ))}
          </div>
            TSX
          end

          it "describes the Select by its trigger, the element the label names" do
            expect(form).to match(/<SelectTrigger\n\s*id="author_id"\n\s*aria-invalid=/)
          end
        else
          it "starts each message on a line of its own, inside the field's paragraph" do
            expect(form).to include(<<-TSX)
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
            TSX
          end
        end
      end
    end

    # Issue #114 — the errors map is a plain object: a name every object has
    # (`constructor`, `toString`) is found on it unless the lookup reads only
    # the map's own keys. A `constructor:references` field reads "constructor".
    # And "base" is the record-level key the block at the top of the form
    # shows: a `base:references` field does not read it too.
    describe "keys a field must not read" do
      [{}, { shadcn: true }].product([{}, { javascript: true }]).each do |design, language|
        flags = (design.keys + language.keys).join(" and ")
        context "with #{flags.empty? ? 'the defaults' : flags}" do
          let(:form) do
            form_for(%w[Race title:string constructor:references base:references], design.merge(language))
          end

          # Runs the form's own `errorsFor`, as generated, in Node, over the
          # errors map the server sent (`wire`, parsed from JSON as the runtime
          # does), and returns what it gives for `keys`.
          def errors_for(wire, *keys)
            definition = form[/^  const errorsFor = .*?;$/m]
            expect(definition).not_to be_nil
            script = <<~JS
              const errors = JSON.parse(#{JSON.generate(JSON.generate(wire))});
              #{definition.sub('(...attrs: string[])', '(...attrs)')}
              process.stdout.write(JSON.stringify(errorsFor(...#{JSON.generate(keys)}), (_, value) =>
                typeof value === "function" ? `function ${value.name}` : value));
            JS
            out, err, status = Open3.capture3("node", "--input-type=module", stdin_data: script)
            expect(status).to be_success, err
            JSON.parse(out)
          end

          it "finds no message under a name every object has", :aggregate_failures do
            expect(errors_for({}, "constructor_id", "constructor")).to eq([])
            expect(errors_for({ "title" => ["Title can't be blank"] }, "toString", "hasOwnProperty", "valueOf",
                              "__proto__", "isPrototypeOf")).to eq([])
            expect(errors_for({ "constructor" => ["Constructor must exist"] }, "constructor_id", "constructor"))
              .to eq(["Constructor must exist"])
            expect(errors_for({ "title" => ["Title can't be blank"], "base" => ["Locked"] }, "title"))
              .to eq(["Title can't be blank"])
          end

          it "reads the constructor field's column and association" do
            expect(form.scan('errorsFor("constructor_id", "constructor")').size).to eq(4)
          end

          it "leaves the record-level key to the block at the top, at a field named base", :aggregate_failures do
            expect(form.scan('errorsFor("base")').size).to eq(2)
            expect(form.scan('errorsFor("base_id")').size).to eq(4)
            expect(form.scan('errorsFor("base_id", "base")')).to be_empty
            expect(form.scan("aria-invalid=").size).to eq(3)
          end
        end
      end
    end
  end

  # ---------------------------------------------------------------------------
  # Issue #111 — a failed search says so. The list reads `error` and `refetch`
  # from useQuery: an alert with a Retry button and no rows when a search fails,
  # none of the rows that failure left behind while a retry or the next term is
  # in flight, and "No … match" only after a search that succeeded. The browser
  # check (spec/browser/clean_build) drives both variants.
  # ---------------------------------------------------------------------------
  describe "a failed search says so instead of showing old rows (Issue #111)", :story_22_111 do
    def list_for(args, options)
      run_scaffold(args, options)
      read("app/javascript/components/#{args.first}List.#{options[:javascript] ? 'jsx' : 'tsx'}")
    end

    [{}, { shadcn: true }].product([{}, { javascript: true }]).each do |design, language|
      flags = (design.keys + language.keys).join(" and ")
      context "with #{flags.empty? ? 'the defaults' : flags}" do
        let(:list) { list_for(%w[Post title:string body:text], design.merge(language)) }

        it "reads the error and the retry from useQuery", :aggregate_failures do
          expect(list).to match(/error: searchError,\n\s*refetch: retrySearch,\n\s*\} = useQuery/)
          expect(list).to include("const searchFailed = searching && searchError != null;")
        end

        it "remembers the rows a failure left behind and shows none of them until a response replaces them",
           :aggregate_failures do
          expect(list).to include(
            "if (searching && searchError != null && (failedRows === null || failedRows.rows !== searchData)) {\n    " \
            "setFailedRows({ rows: searchData });\n  }"
          )
          expect(list).to include("const staleRows = failedRows !== null && failedRows.rows === searchData;")
          expect(list)
            .to include("const source = searching ? (staleRows ? [] : searchData ?? initialRows) : initialRows;")
        end

        it "shows a generic alert naming the term, with a Retry button, and never the server's message",
           :aggregate_failures do
          failure = list[/\{searchFailed && \(.*?\n      \)\}/m]
          expect(failure).not_to be_nil
          expect(failure)
            .to match(%r{<p role="alert"[^>]*>\s*Could not load the posts matching “\{q\.trim\(\)\}”\.\s*</p>})
          expect(failure).to match(/onClick=\{retrySearch\}>\s*Retry\s*</)
          expect(failure).not_to include("searchError")
          expect(failure).not_to include("message")
        end

        it "says nothing matched only after a search that succeeded" do
          expect(list).to include("{searching && !searchLoading && !searchFailed && rows.length === 0 && (")
        end

        it "shows the error only while searching, so a cleared box shows every row without it" do
          expect(list.scan("{searchFailed && (").size).to eq(1)
        end
      end
    end

    it "types the remembered rows in the .tsx output and leaves them untyped in .jsx", :aggregate_failures do
      expect(list_for(%w[Post title:string], {}))
        .to include("useState<{ rows: PostRow[] | undefined } | null>(null);")
      expect(list_for(%w[Post title:string], javascript: true))
        .to include("const [failedRows, setFailedRows] = useState(null);")
    end
  end

  # ---------------------------------------------------------------------------
  # Issue #112 — the list sends no blank search. It passes `null` to useQuery
  # while the box is blank (or spaces), which pauses the hook: no request on
  # mount or on clearing. While a search's first response is pending it keeps
  # the server-rendered rows; a failure is remembered only while searching and
  # forgotten when the box is cleared. The browser check (spec/browser/
  # clean_build) counts the requests in both variants.
  # ---------------------------------------------------------------------------
  describe "a scaffolded list sends no blank search (Issue #112)", :story_22_112 do
    def list_for(args, options)
      run_scaffold(args, options)
      read("app/javascript/components/#{args.first}List.#{options[:javascript] ? 'jsx' : 'tsx'}")
    end

    [{}, { shadcn: true }].product([{}, { javascript: true }]).each do |design, language|
      flags = (design.keys + language.keys).join(" and ")
      context "with #{flags.empty? ? 'the defaults' : flags}" do
        let(:list) { list_for(%w[Post title:string body:text], design.merge(language)) }

        it "asks useQuery for the search only while the term has a non-blank character", :aggregate_failures do
          expect(list).to include("const searching = q.trim().length > 0;")
          expect(list)
            .to match(/useQuery(<PostRow\[\]>)?\(searching \? searchPosts : null, \{ q: q\.trim\(\) \}\);/)
          code = list.lines.grep_v(%r{\A\s*//}).join
          expect(code.scan("useQuery").size).to eq(2) # the import and the one call
          expect(code).not_to include("useQuery(searchPosts")
          expect(code).not_to include("useQuery<PostRow[]>(searchPosts")
        end

        it "keeps the server-rendered rows while a search's first response is pending" do
          expect(list)
            .to include("const source = searching ? (staleRows ? [] : searchData ?? initialRows) : initialRows;")
        end

        it "remembers a failure only while searching and forgets it when the box is cleared" do
          expect(list).to include(<<-JS)
  if (searching && searchError != null && (failedRows === null || failedRows.rows !== searchData)) {
    setFailedRows({ rows: searchData });
  } else if (!searching && failedRows !== null) {
    setFailedRows(null);
  }
          JS
        end
      end
    end

    it "pauses the search of a resource other than Post on its own accessor", :aggregate_failures do
      expect(list_for(%w[BlogPost title:string], {}))
        .to include("useQuery<BlogPostRow[]>(searching ? searchBlogPosts : null, { q: q.trim() });")
      expect(list_for(%w[BlogPost title:string], shadcn: true, javascript: true))
        .to include("useQuery(searching ? searchBlogPosts : null, { q: q.trim() });")
    end
  end

  # ---------------------------------------------------------------------------
  # Issue #113 — the index and the search list rows in one order: the model's
  # primary key (`id` in an ordinary app), highest first. The generated index
  # expression and query run against SQLite, with and without a model default
  # scope that orders the records itself, and with a key named `post_id`.
  # ---------------------------------------------------------------------------
  describe "a scaffolded index and search share one row order (Issue #113)", :story_22_113 do
    [{}, { shadcn: true }].each do |design|
      it "orders the index and the search by the primary key, highest first#{' (--shadcn)' if design[:shadcn]}",
         :aggregate_failures do
        run_scaffold(%w[Post title:string body:text], design)
        controller = read("app/controllers/posts_controller.rb")
        query = read("app/queries/posts_query.rb")

        expect(controller).to include("@posts = Post.order(Post.arel_table[Post.primary_key].desc)")
        expect(controller).not_to include("Post.all")
        expect(query).to include("scope.order(Post.arel_table[Post.primary_key].desc)")
      end
    end

    # Runs the generated `index` expression and `search_posts` in a separate
    # Ruby process (no Active Record state leaks into this suite) and returns
    # the primary key column and the ids each one lists, in order. SQLite runs
    # in strict mode, so a column the table lacks raises as on PostgreSQL or
    # MySQL instead of being read as a string literal. With +prefixed_key+ the
    # app sets `primary_key_prefix_type = :table_name_with_underscore`, so the
    # table's key, created as Rails' migration creates it, is `post_id`. With
    # +key+ the table's primary key column has that name and the model sets
    # `self.primary_key` to it.
    def ids_in_order(default_scope: false, prefixed_key: false, key: nil)
      run_scaffold(%w[Post title:string body:text])
      index_expr = read("app/controllers/posts_controller.rb")[/^\s*@posts = (.+)$/, 1]
      script = <<~RUBY
        require "active_record"
        require "json"
        ActiveRecord::Base.establish_connection(adapter: "sqlite3", database: ":memory:", strict: true)
        #{'ActiveRecord::Base.primary_key_prefix_type = :table_name_with_underscore' if prefixed_key}
        ActiveRecord::Base.connection.create_table(:posts#{', id: false' if key}) do |t|
          #{"t.primary_key #{key.inspect}" if key}
          t.string :title
          t.text :body
        end
        class Post < ActiveRecord::Base
          #{"self.primary_key = #{key.inspect}" if key}
          #{'default_scope { order(title: :asc) }' if default_scope}
        end
        class ApplicationQuery; end
        load #{File.join(app_root, 'app/queries/posts_query.rb').inspect}
        # Inserted out of title order, with a tie on "Beta".
        [["Beta", "one nota"], ["Alpha", "two nota"], ["Beta", "three nota"]].each do |title, body|
          Post.create!(title: title, body: body)
        end
        query = PostsQuery.new
        print JSON.generate(
          key: Post.primary_key,
          index: (#{index_expr}).map(&:id),
          blank: query.search_posts(q: "").map { |row| row[:id] },
          term: query.search_posts(q: "nota").map { |row| row[:id] }
        )
      RUBY
      out, err, status = Open3.capture3(RbConfig.ruby, stdin_data: script)
      raise "the order script failed: #{err}" unless status.success?

      JSON.parse(out)
    end

    it "lists the same ids in the same order on the index, a blank search and a search keeping every record" do
      expect(ids_in_order).to eq("key" => "id", "index" => [3, 2, 1], "blank" => [3, 2, 1], "term" => [3, 2, 1])
    end

    it "keeps a default scope's order first in both, id breaking its ties highest first" do
      expect(ids_in_order(default_scope: true))
        .to eq("key" => "id", "index" => [2, 3, 1], "blank" => [2, 3, 1], "term" => [2, 3, 1])
    end

    it "orders by the model's primary key when it is not named id (primary_key_prefix_type)" do
      expect(ids_in_order(prefixed_key: true))
        .to eq("key" => "post_id", "index" => [3, 2, 1], "blank" => [3, 2, 1], "term" => [3, 2, 1])
    end

    it "orders by a primary key whose name is not a plain column name (self.primary_key = \"código\")" do
      expect(ids_in_order(key: "código"))
        .to eq("key" => "código", "index" => [3, 2, 1], "blank" => [3, 2, 1], "term" => [3, 2, 1])
    end
  end

  # ---------------------------------------------------------------------------
  # Issue #116 — `--per-page=N` pages the index and the search, by primary key.
  # Without it the scaffold writes what it wrote before. The generated query
  # and the index expression run against strict SQLite; the browser check
  # (spec/browser/clean_build) walks the pages of both list variants.
  # ---------------------------------------------------------------------------
  describe "the list and the search come in pages under --per-page (Issue #116)", :story_22_116 do
    let(:five_posts) do
      <<~RUBY
        [["Beta", "one nota"], ["Alpha", "two nota"], ["Gamma", "three"], ["Alpha", "four nota"], ["Delta", "five nota"]]
          .each { |title, body| Post.create!(title: title, body: body) }
      RUBY
    end

    def list_for(args, options)
      run_scaffold(args, options)
      read("app/javascript/components/#{args.first}List.#{options[:javascript] ? 'jsx' : 'tsx'}")
    end

    describe "the option" do
      %w[0 -1 2.5 abc 1e3].push("").each do |value|
        it "stops before writing anything for --per-page=#{value.inspect}", :aggregate_failures do
          expect { build(%w[Post title:string], ["--per-page=#{value}"]) }
            .to raise_error(Thor::Error,
                            /--per-page takes a positive whole number of rows.*got #{Regexp.escape(value.inspect)}/)
          expect(Dir.children(app_root)).to eq(["config"])
        end
      end

      it "names a bare --per-page as no number" do
        expect { build(%w[Post title:string], ["--per-page"]) }
          .to raise_error(Thor::Error, /got no number/)
      end

      it "takes a positive whole number, as a word or a value", :aggregate_failures do
        expect(build(%w[Post title:string], ["--per-page=20"]).send(:per_page)).to eq(20)
        expect(build(%w[Post title:string], ["--per-page", "7"]).send(:per_page)).to eq(7)
        expect(build(%w[Post title:string], per_page: 3).send(:per_page)).to eq(3)
        expect(build(%w[Post title:string], []).send(:per_page)).to be_nil
      end
    end

    it "writes nothing of the pages without the option" do
      run_scaffold(%w[Post title:string body:text])
      written = Dir.glob(File.join(app_root, "**/*"), File::FNM_DOTMATCH).select { |f| File.file?(f) }
      expect(written.map { |f| File.read(f) }.grep(/PER_PAGE|cursor|Cursor|reorder/)).to be_empty
    end

    [{}, { shadcn: true }].product([{}, { javascript: true }]).each do |design, language|
      flags = (design.keys + language.keys).join(" and ")
      context "with #{flags.empty? ? 'the defaults' : flags}" do
        let(:options) { design.merge(language).merge(per_page: "3") }
        let(:list) { list_for(%w[Post title:string body:text], options) }

        it "pages the index through the query, with its next cursor", :aggregate_failures do
          list
          expect(read("app/controllers/posts_controller.rb"))
            .to include("@posts, @next_cursor = PostsQuery.page(Post.all)")
          expect(read("app/views/posts/index.html.erb"))
            .to include("<PostList posts={rows} nextCursor={@next_cursor} />")
          query = read("app/queries/posts_query.rb")
          expect(query).to include("PER_PAGE = 3\n")
          expect(query).to include("def search_posts(q:, cursor: nil)")
          expect(query).to include("scope = scope.where(key.lt(cursor)) if cursor.present?")
          expect(query).to include("records = scope.reorder(key.desc).limit(PER_PAGE + 1).to_a")
          expect(query)
            .to include("{ rows: records.map { |record| self.class.row(record) }, next_cursor: next_cursor }")
        end

        it "asks the query while searching or past the first page, the first page's cursor left out",
           :aggregate_failures do
          expect(list).to include("const asking = searching || cursor !== null;")
          expect(list).to match(/useQuery(<PostPage>)?\(asking \? searchPosts : null, \{ q: q\.trim\(\), cursor/)
          expect(list).to include("(asking ? searchPosts : null, { q: q.trim(), cursor: cursor ?? undefined });")
          code = list.lines.grep_v(%r{\A\s*//}).join
          expect(code.scan("useQuery").size).to eq(2) # the import and the one call
        end

        it "goes back to the first page when the term changes, spaces aside" do
          expect(list).to include("if (e.target.value.trim() !== q.trim()) setCursors([null]);")
        end

        it "moves between pages from the render's own cursors, never while a page loads", :aggregate_failures do
          expect(list).to include("disabled={cursors.length === 1 || pageLoading} " \
                                  "onClick={() => setCursors(cursors.slice(0, -1))}")
          expect(list).to include("disabled={nextCursor === null || pageLoading} " \
                                  "onClick={() => setCursors([...cursors, nextCursor])}")
          expect(list).to include("const pageLoading = asking && searchLoading;")
        end

        it "hides the page a failure left behind, and its next cursor, until a response replaces it",
           :aggregate_failures do
          expect(list).to include("const stalePage = failedPage !== null && failedPage.page === searchData;")
          expect(list)
            .to include("const source = asking ? (stalePage ? [] : searchData?.rows ?? initialRows) : initialRows;")
          expect(list).to include(
            "const nextCursor = asking ? (stalePage ? null : searchData?.next_cursor ?? null) : firstNextCursor;"
          )
          expect(list).to include("const searchFailed = asking && searchError != null;")
          expect(list).to include('"Could not load the posts."')
        end

        it "says a page left empty is empty, and keeps the controls" do
          expect(list).to include('morePages ? "No posts left on this page."')
        end
      end
    end

    it "types the page in the .tsx output", :aggregate_failures do
      list = list_for(%w[Post title:string], per_page: "3")
      expect(list).to include("type PostPage = { rows: PostRow[]; next_cursor: string | null };")
      expect(list).to include("}: { posts?: PostRow[]; nextCursor?: string | null; emptyLabel?: string }) {")
      expect(list).to include("useState<(string | null)[]>([null]);")
      # FR100: the view passes `nextCursor`, which the contract must know.
      expect(list).to include('props: { posts: "required", nextCursor: "optional" },')
    end

    # The TypeScript the paged .tsx list carries, each pattern checked against
    # it so that none is vacuous; the --javascript list carries none of it.
    typescript = {
      "a type alias" => /^type \w+ =/,
      "the FR100 contract" => /__ruactContract/,
      "a generic call" => /\b(?:useState|useQuery|Set)</,
      "an `as` assertion" => /\bas (?:keyof\b|\{)/,
      "a return type" => /\): (?:number|string|boolean|void|Promise<)/,
      "a parameter or field type" => /\w\??: (?:string|number|boolean|unknown|Post(?:Row|Page))\b/,
      "a typed destructured parameter" => /\}: \{/
    }
    [{}, { shadcn: true }].each do |design|
      variant = design.empty? ? "default" : "--shadcn"
      typescript.each do |what, pattern|
        it "writes no #{what} in the paged --javascript #{variant} list", :aggregate_failures do
          args = %w[Post title:string body:text published:boolean views:integer published_on:date author:references]
          code = lambda do |options|
            list = generated_alone(args, design.merge(per_page: "3").merge(options),
                                   "app/javascript/components/PostList.#{options[:javascript] ? 'jsx' : 'tsx'}")
            list.lines.grep_v(%r{\A\s*//}).join
          end
          expect(code.call({})).to match(pattern)
          expect(code.call(javascript: true)).not_to match(pattern)
        end
      end
    end

    it "pages a resource other than Post through its own query and accessor", :aggregate_failures do
      list = list_for(%w[BlogPost title:string], per_page: "5", shadcn: true)
      expect(read("app/controllers/blog_posts_controller.rb"))
        .to include("@blog_posts, @next_cursor = BlogPostsQuery.page(BlogPost.all)")
      expect(read("app/queries/blog_posts_query.rb")).to include("key = BlogPost.arel_table[BlogPost.primary_key]")
      expect(read("app/views/blog_posts/index.html.erb"))
        .to include("<BlogPostList blogPosts={rows} nextCursor={@next_cursor} />")
      expect(list).to include("useQuery<BlogPostPage>(asking ? searchBlogPosts : null,")
    end

    # Runs the scaffold in a directory of its own and returns +path+ there.
    def generated_alone(args, options, path, test_framework: :rspec)
      Dir.mktmpdir("ruact_scaffold_spec") do |root|
        FileUtils.mkdir_p(File.join(root, "config"))
        File.write(File.join(root, "config/routes.rb"), "Rails.application.routes.draw do\nend\n")
        gen = described_class.new(args, options, destination_root: root)
        allow(gen).to receive(:host_test_framework).and_return(test_framework)
        silently do
          %i[create_controller add_resource_route create_queries add_query_route create_views create_components
             create_smoke_spec create_controller_test].each { |task| gen.public_send(task) }
        end
        File.read(File.join(root, path))
      end
    end

    it "writes the request spec and the Minitest controller test it writes without the option", :aggregate_failures do
      args = %w[Post title:string author:references]
      spec = "spec/requests/posts_spec.rb"
      test = "test/controllers/posts_controller_test.rb"
      expect(generated_alone(args, { per_page: "2" }, spec)).to eq(generated_alone(args, {}, spec))
      expect(generated_alone(args, { per_page: "2" }, test, test_framework: :test_unit))
        .to eq(generated_alone(args, {}, test, test_framework: :test_unit))
    end

    {
      "type-tests/scaffold" => [%w[Post title:string body:text published:boolean views:integer published_at:datetime
                                   author:references], { shadcn: true }],
      "type-tests/scaffold/agnostic" => [%w[Post title:string body:text published:boolean views:integer
                                            published_on:date published_at:datetime author:references], {}]
    }.each do |dir, (args, options)|
      it "PostList.tsx under --per-page=20 stays byte-identical to #{dir}/PaginatedPostList.tsx" do
        fixture_path = "vendor/javascript/vite-plugin-ruact/#{dir}/PaginatedPostList.tsx"
        fixture = File.read(File.expand_path("../../#{fixture_path}", __dir__))
        expect(generated_alone(args, options.merge(per_page: "20"), "app/javascript/components/PostList.tsx"))
          .to eq(fixture), "Generated PostList.tsx (--per-page=20) drifted from #{fixture_path}: regenerate it " \
                           "and re-run `npm run typecheck`."
      end
    end

    # Runs the generated query and the index expression in a separate Ruby
    # process on strict in-memory SQLite (no Active Record state leaks into
    # this suite) and returns what +body+ prints. +body+ sees `index` (the
    # controller's expression), `query` (a query instance) and `walk(q)` (the
    # ids of each page of a search for +q+, following the next cursors).
    def run_paged(args, body, per_page: 2, **schema)
      columns = schema.fetch(:columns, "t.string :title\n t.text :body")
      model = schema.fetch(:model, "")
      key = schema[:key]
      run_scaffold(args, per_page: per_page.to_s)
      name = args.first
      plural = name.underscore.pluralize
      controller = read("app/controllers/#{plural}_controller.rb")
      index_expr = controller[/^\s*@#{plural}, @next_cursor = (.+)$/, 1]
      raise "no paged index in the controller" unless index_expr

      script = <<~RUBY
        require "active_record"
        require "json"
        ActiveRecord::Base.establish_connection(adapter: "sqlite3", database: ":memory:", strict: true)
        ActiveRecord::Base.connection.create_table(:#{plural}#{', id: false' if key}) do |t|
          #{"t.primary_key #{key.inspect}" if key}
          #{columns}
        end
        class #{name} < ActiveRecord::Base
          #{"self.primary_key = #{key.inspect}" if key}
          #{model}
        end
        class ApplicationQuery; end
        load #{File.join(app_root, "app/queries/#{plural}_query.rb").inspect}
        query = #{name.pluralize}Query.new
        index = -> { #{index_expr} }
        walk = lambda do |q|
          pages = []
          cursor = nil
          loop do
            page = query.#{"search_#{plural}"}(q: q, **(cursor ? { cursor: cursor } : {}))
            raise "a page of \#{page[:rows].size} rows" if page[:rows].size > #{per_page}
            pages << page[:rows].map { |row| row[:id] }
            break unless (cursor = page[:next_cursor])
            raise "a cursor that is not a string: \#{cursor.inspect}" unless cursor.is_a?(String)
          end
          pages
        end
        #{body}
      RUBY
      out, err, status = Open3.capture3(RbConfig.ruby, stdin_data: script)
      raise "the paging script failed: #{err}" unless status.success?

      JSON.parse(out)
    end

    it "cuts the index and each search into pages of at most N rows, highest primary key first" do
      result = run_paged(%w[Post title:string body:text], <<~RUBY)
        #{five_posts}
        records, cursor = index.call
        print JSON.generate(index: records.map(&:id), cursor: cursor, blank: walk.call(""), term: walk.call("nota"),
                            none: walk.call("nothing"))
      RUBY
      expect(result).to eq("index" => [5, 4], "cursor" => "4", "blank" => [[5, 4], [3, 2], [1]],
                           "term" => [[5, 4], [2, 1]], "none" => [[]])
    end

    it "answers one page, without a next cursor, when the records fill it exactly" do
      result = run_paged(%w[Post title:string body:text], <<~RUBY, per_page: 5)
        #{five_posts}
        records, cursor = index.call
        print JSON.generate(index: records.map(&:id), cursor: cursor, blank: walk.call(""))
      RUBY
      expect(result).to eq("index" => [5, 4, 3, 2, 1], "cursor" => nil, "blank" => [[5, 4, 3, 2, 1]])
    end

    it "orders the pages by the primary key alone, a default scope's order left out" do
      result = run_paged(%w[Post title:string body:text], <<~RUBY, model: "default_scope { order(title: :asc) }")
        #{five_posts}
        print JSON.generate(index: index.call.first.map(&:id), blank: walk.call(""), term: walk.call("nota"))
      RUBY
      expect(result).to eq("index" => [5, 4], "blank" => [[5, 4], [3, 2], [1]], "term" => [[5, 4], [2, 1]])
    end

    it "keeps every other record reachable once after a deletion on a later page" do
      result = run_paged(%w[Post title:string body:text], <<~RUBY)
        #{five_posts}
        second = query.search_posts(q: "", cursor: "4") # page 2: [3, 2]
        Post.destroy(3)
        after_it = query.search_posts(q: "", cursor: second[:next_cursor])
        again = query.search_posts(q: "", cursor: "4")
        print JSON.generate(second: second[:rows].map { |r| r[:id] }, after_it: after_it[:rows].map { |r| r[:id] },
                            again: again[:rows].map { |r| r[:id] }, walk: walk.call(""))
      RUBY
      expect(result).to eq("second" => [3, 2], "after_it" => [1], "again" => [2, 1], "walk" => [[5, 4], [2, 1]])
    end

    it "pages by a primary key that is not named id (primary_key_prefix_type and a quoted name)", :aggregate_failures do
      [{ key: "post_id" }, { key: "código" }].each do |opts|
        result = run_paged(%w[Post title:string body:text], <<~RUBY, **opts)
          #{five_posts}
          print JSON.generate(key: Post.primary_key, blank: walk.call(""), term: walk.call("nota"))
        RUBY
        expect(result).to eq("key" => opts[:key], "blank" => [[5, 4], [3, 2], [1]], "term" => [[5, 4], [2, 1]])
      end
    end

    it "pages a model without text columns: a term matches nothing, a blank box pages every record" do
      result = run_paged(%w[Tag count:integer], <<~RUBY, columns: "t.integer :count")
        3.times { |n| Tag.create!(count: n) }
        print JSON.generate(index: index.call.first.map(&:id), blank: walk.call(""), term: query.search_tags(q: "1"))
      RUBY
      expect(result)
        .to eq("index" => [3, 2], "blank" => [[3, 2], [1]], "term" => { "rows" => [], "next_cursor" => nil })
    end

    it "serializes a references column in each paged row" do
      columns = "t.string :title\n t.integer :author_id"
      result = run_paged(%w[Entry title:string author:references], <<~RUBY, columns: columns)
        3.times { |n| Entry.create!(title: "Entry \#{n}", author_id: 40 + n) }
        print JSON.generate(query.search_entries(q: ""))
      RUBY
      expect(result).to eq("rows" => [{ "id" => 3, "title" => "Entry 2", "author_id" => 42 },
                                      { "id" => 2, "title" => "Entry 1", "author_id" => 41 }],
                           "next_cursor" => "2")
    end
  end

  # ---------------------------------------------------------------------------
  # Issue #110 — the CHANGELOG's upgrade path re-runs the scaffold with
  # `--skip --skip-collision-check` after deleting the form. `--skip` keeps a
  # controller and a request spec that were there before the run; a first run
  # still writes ruact's over the stubs `resource` writes in that run, and a
  # run without `--skip` replaces them as before.
  # ---------------------------------------------------------------------------
  describe "--skip keeps a controller and request spec that were there before (Issue #110)", :story_22_110 do
    let(:controller_path) { "app/controllers/posts_controller.rb" }
    let(:spec_path) { "spec/requests/posts_spec.rb" }

    def write_file(path, content)
      FileUtils.mkdir_p(File.dirname(File.join(app_root, path)))
      File.write(File.join(app_root, path), content)
    end

    def rspec_gen(options = {})
      gen = build(%w[Post title:string body:text], options)
      allow(gen).to receive(:host_test_framework).and_return(:rspec)
      gen
    end

    it "keeps an edited controller and request spec under --skip, without asking", :aggregate_failures do
      write_file(controller_path, "# edited controller\n")
      write_file(spec_path, "# edited spec\n")
      gen = rspec_gen(skip: true)
      allow(gen.shell).to receive(:file_collision)

      silently do
        gen.create_controller
        gen.create_smoke_spec
      end

      expect(gen.shell).not_to have_received(:file_collision)
      expect(read(controller_path)).to eq("# edited controller\n")
      expect(read(spec_path)).to eq("# edited spec\n")
    end

    it "writes ruact's controller and spec over the stubs `resource` writes in a first run with --skip",
       :aggregate_failures do
      gen = rspec_gen(skip: true) # built before the run: neither file exists yet
      write_file(controller_path, "class PostsController < ApplicationController\nend\n")
      write_file(spec_path, "RSpec.describe \"Posts\", type: :request do\nend\n")

      silently do
        gen.create_controller
        gen.create_smoke_spec
      end

      expect(read(controller_path)).to include("include Ruact::Server")
      expect(read(spec_path)).to include(%("Accept" => "application/json"))
    end

    it "replaces an edited controller and request spec without --skip, as before", :aggregate_failures do
      write_file(controller_path, "# edited controller\n")
      write_file(spec_path, "# edited spec\n")
      gen = rspec_gen

      silently do
        gen.create_controller
        gen.create_smoke_spec
      end

      expect(read(controller_path)).to include("include Ruact::Server")
      expect(read(spec_path)).to include(%("Accept" => "application/json"))
    end
  end

  # Issue #115 — the generated files speak to the people who maintain the
  # app: no planning ids or project shorthand, no explanation repeated per
  # field, and one definition of the row the index and the search send.
  describe "readable generated code, one list row (Issue #115)", :story_22_115 do
    let(:every_type) do
      %w[Post title:string body:text published:boolean views:integer price:decimal published_on:date
         published_at:datetime author:references editor:references]
    end

    # The vocabulary of the project's plans, which an app's code has no use for.
    let(:internal_reference) do
      Regexp.union(
        /\bStory\b/, /\bEpic\b/, /\bN?FR\d+/, /\bAC\d/, /\bADR\b/, /\bv2\b/, /Bucket[- _]?(?:2|two)/i,
        /\bPhase[- ]?\d/i, /golden/i, /\b(?:9|1\d|2\d)\.\d+[a-z]?\b/, /\bD\d\b/, /\b(?:REQ|INV)-\d/,
        /issue #\d/i, /#1\d\d\b/, /review round/i, /forfeit/i, /\bINERT\b/
      )
    end

    # Every file a run writes, by path, the routes included.
    def written_files(args, options, test_framework)
      Dir.mktmpdir("ruact_scaffold_spec") do |root|
        FileUtils.mkdir_p(File.join(root, "config"))
        File.write(File.join(root, "config/routes.rb"), "Rails.application.routes.draw do\nend\n")
        gen = described_class.new(args, options, destination_root: root)
        allow(gen).to receive(:host_test_framework).and_return(test_framework)
        silently do
          %i[create_controller add_resource_route create_queries add_query_route create_views create_components
             create_smoke_spec create_controller_test].each { |task| gen.public_send(task) }
        end
        paths = Dir.glob("**/*", base: root).select { |path| File.file?(File.join(root, path)) }
        paths.to_h { |path| [path, File.read(File.join(root, path))] }
      end
    end

    # The comment lines of +text+, comment markers dropped.
    def comment_lines(text)
      text.each_line.filter_map do |line|
        line[%r{\A\s*(?://|#|<%#|\{/\*)\s?(.*)}, 1]&.strip
      end
    end

    combinations = [{}, { shadcn: true }, { shadcn: true, skip_shadcn_check: true }].product(
      [{}, { javascript: true }], [{}, { per_page: "3" }], %i[rspec test_unit]
    )
    combinations.each do |design, language, paging, framework|
      label = design.merge(language).merge(paging)
      context "with #{label.empty? ? 'the defaults' : label.inspect} under #{framework}" do
        let(:options) { design.merge(language).merge(paging) }
        let(:files) do
          [every_type, %w[Tally count:integer flag:boolean], %w[Thing]].each_with_object({}) do |args, all|
            all.merge!(written_files(args, options, framework))
          end
        end

        it "writes no internal reference in any file", :aggregate_failures do
          expect(files.keys).to include("app/controllers/posts_controller.rb", "app/queries/posts_query.rb",
                                        "config/routes.rb")
          files.each do |path, text|
            text.each_line.with_index(1) do |line, number|
              expect(line).not_to match(internal_reference), "#{path}:#{number}: #{line.strip}"
            end
          end
        end

        it "explains nothing twice in a file" do
          files.each do |path, text|
            repeated = comment_lines(text).select { |line| line.length > 20 }.tally.select { |_, n| n > 1 }
            expect(repeated).to be_empty, "#{path} repeats #{repeated.keys.inspect}"
          end
        end
      end
    end

    it "says no internal reference in its help or its messages", :aggregate_failures do
      texts = described_class.class_options.values.filter_map(&:description)
      texts << described_class.desc
      gen = build(%w[Post title:string], shadcn: true)
      texts << gen.missing_shadcn_message << gen.partial_shadcn_message
      [%w[Post title:money], %w[Admin::Post title:string]].each do |args|
        build(args)
      rescue Thor::Error => e
        texts << e.message
      end
      begin
        build(%w[Post title:string], per_page: "0")
      rescue Thor::Error => e
        texts << e.message
      end
      expect(texts.size).to be > 10
      texts.each { |text| expect(text).not_to match(internal_reference), text }
    end

    it "explains the row's conversions once, above the row, and only those its columns need", :aggregate_failures do
      query = written_files(every_type, {}, :rspec)["app/queries/posts_query.rb"]
      expect(query.scan("YYYY-MM-DD\"").size).to eq(1)
      expect(query).to include("decimals as numbers")
      plain = written_files(%w[Post title:string], {}, :rspec)["app/queries/posts_query.rb"]
      expect(plain).not_to include("It sends")
      form = written_files(every_type, {}, :rspec)["app/javascript/components/PostForm.tsx"]
      expect(form.scan("holds a string").size).to eq(1)
    end

    it "types the delete dialog's record with the one field its title reads", :aggregate_failures do
      designs = [{}, { shadcn: true }]
      { %w[Post title:string body:text] => "post: { title: string | null };",
        %w[Note body:text views:integer] => "note: { body: string | null };",
        %w[Tally count:integer] => "tally: { id: number };" }.each do |args, type|
        path = "app/javascript/components/#{args.first}DeleteDialog.tsx"
        designs.each do |design|
          dialog = written_files(args, design, :rspec)[path]
          expect(dialog).to include(type)
          expect(dialog).not_to include("#{args.first}Row")
        end
      end
    end

    it "builds the index's rows and each search's with the query's row method", :aggregate_failures do
      [{}, { per_page: "3" }].each do |paging|
        files = written_files(%w[Post title:string], paging, :rspec)
        expect(files["app/views/posts/index.html.erb"])
          .to include("<% rows = @posts.map { |post| PostsQuery.row(post) } %>")
        query = files["app/queries/posts_query.rb"]
        expect(query).to include("def self.row(record)")
        expect(query.scan("self.class.row(record)").size).to eq(1)
        expect(query).not_to match(/^\s*private\b/)
      end
    end

    # Runs the generated index view's rows, the search and the edit view's
    # record in a separate Ruby process on strict in-memory SQLite, for one
    # record with every type, and returns the Ruby values each builds, as JSON
    # and by Ruby class. That is what the server sends, not what the browser
    # reads: the index page's React payload carries an integer beyond
    # JavaScript's safe range as a BigInt, the search's JSON as a number.
    # +edit_row+ changes the query's row method before it runs.
    def rows_on_sqlite(paging, edit_row: nil)
      run_scaffold(every_type, paging)
      query_path = File.join(app_root, "app/queries/posts_query.rb")
      File.write(query_path, edit_row.call(File.read(query_path))) if edit_row
      controller = read("app/controllers/posts_controller.rb")
      index_assign = controller[/def index\n(?:\s*#.*\n)*\s*(@posts.+)$/, 1]
      rows_expr = read("app/views/posts/index.html.erb")[/<% rows = (.+) %>/, 1]
      initial_expr = read("app/views/posts/edit.html.erb")[/<% initial = (.+) %>/, 1]
      raise "the index, its view or the edit view changed shape" unless index_assign && rows_expr && initial_expr

      script = <<~RUBY
        require "active_record"
        require "json"
        ActiveRecord::Base.establish_connection(adapter: "sqlite3", database: ":memory:", strict: true)
        ActiveRecord::Base.connection.create_table(:posts) do |t|
          t.string :title
          t.text :body
          t.boolean :published
          t.integer :views
          t.decimal :price, precision: 10, scale: 2
          t.date :published_on
          t.datetime :published_at
          t.integer :author_id
          t.integer :editor_id
        end
        class Post < ActiveRecord::Base; end
        class ApplicationQuery; end
        load #{query_path.inspect}
        record = Post.create!(title: "A note", body: "Long text", published: true, views: 2**60,
                              price: BigDecimal("12.50"), published_on: Date.new(2026, 12, 25),
                              published_at: Time.utc(2026, 12, 25, 9, 30, 15), author_id: 7, editor_id: nil)
        #{index_assign}
        rows = #{rows_expr}
        result = PostsQuery.new.search_posts(q: "note")
        search = result.is_a?(Hash) ? result[:rows] : result
        @post = Post.find(record.id)
        initial = #{initial_expr}
        classes = ->(row) { row.to_h { |key, value| [key.to_s, value.class.name] } }
        print JSON.generate(index: rows, search: search, edit: [initial],
                            index_classes: rows.map(&classes), search_classes: search.map(&classes),
                            edit_classes: [classes.call(initial)])
      RUBY
      out, err, status = Open3.capture3(RbConfig.ruby, stdin_data: script)
      raise "the row script failed: #{err}" unless status.success?

      JSON.parse(out)
    end

    [{}, { per_page: "3" }].each do |paging|
      context(paging.empty? ? "without pages" : "with --per-page") do
        it "builds the same fields and Ruby values for the index and the search, as the edit view does",
           :aggregate_failures do
          result = rows_on_sqlite(paging)
          expect(result["index"]).to eq(result["search"])
          expect(result["index_classes"]).to eq(result["search_classes"])
          # The fields and values the list received before the row method:
          # the edit view still builds them inline, from the same conversions.
          expect(result["index"]).to eq(result["edit"])
          expect(result["index_classes"]).to eq(result["edit_classes"])
          expect(result["index"].first).to eq(
            "id" => 1, "title" => "A note", "body" => "Long text", "published" => true, "views" => 2**60,
            "price" => 12.5, "published_on" => "2026-12-25", "published_at" => "2026-12-25T09:30",
            "author_id" => 7, "editor_id" => nil
          )
          expect(result["index_classes"].first).to include("views" => "Integer", "price" => "Float",
                                                           "published_at" => "String", "published" => "TrueClass")
        end

        it "carries a field added to the row method on the index and in the search", :aggregate_failures do
          add_field = lambda do |query|
            query.sub("      id: record.id,\n", "      id: record.id,\n      slug: record.title.parameterize,\n")
          end
          result = rows_on_sqlite(paging, edit_row: add_field)
          expect(result["index"].first).to include("slug" => "a-note")
          expect(result["search"].first).to include("slug" => "a-note")
          expect(result["edit"].first).not_to have_key("slug")
        end
      end
    end

    # Runs +search_posts+ of the query generated for +args+ (after +edit+) on
    # strict in-memory SQLite, with one post, for each of +terms+: the rows it
    # answers, or the class of the error it raises.
    def search_on_sqlite(args, paging, terms, edit:)
      run_scaffold(args, paging)
      query_path = File.join(app_root, "app/queries/posts_query.rb")
      File.write(query_path, edit.call(File.read(query_path)))
      script = <<~RUBY
        require "active_record"
        require "json"
        ActiveRecord::Base.establish_connection(adapter: "sqlite3", database: ":memory:", strict: true)
        ActiveRecord::Base.connection.create_table(:posts) do |t|
          t.text :body
          t.boolean :published
        end
        class Post < ActiveRecord::Base; end
        class ApplicationQuery; end
        load #{query_path.inspect}
        Post.create!(body: "A long body", published: true)
        answers = #{terms.inspect}.map do |term|
          result = PostsQuery.new.search_posts(q: term)
          result.is_a?(Hash) ? result[:rows] : result
        rescue StandardError => e
          e.class.name
        end
        print JSON.generate(answers)
      RUBY
      out, err, status = Open3.capture3(RbConfig.ruby, stdin_data: script)
      raise "the search script failed: #{err}" unless status.success?

      JSON.parse(out)
    end

    # The guide's steps to leave a large column out of the list, when that
    # column is the only one the search matches (Post body:text
    # published:boolean): an empty `columns` is an SQL error, so the guide
    # gives the branch the generator writes for a model with no string or text
    # column.
    [{}, { per_page: "3" }].each do |paging|
      context("when the only column searched is left out, #{paging.empty? ? 'without pages' : 'with pages'}") do
        let(:args) { %w[Post body:text published:boolean] }
        let(:drop_row_field) { ->(query) { query.sub("      body: record.body,\n", "") } }

        it "fails on a term with an empty columns list", :aggregate_failures do
          empty = ->(query) { drop_row_field.call(query).sub("%w[body]", "%w[]") }
          answers = search_on_sqlite(args, paging, ["", "body"], edit: empty)
          expect(answers.first).to eq([{ "id" => 1, "published" => true }])
          expect(answers.last).to eq("ActiveRecord::StatementInvalid")
        end

        it "lists every post on a blank term and none on a term with the generator's branch", :aggregate_failures do
          branch = written_files(%w[Post published:boolean], paging, :rspec)["app/queries/posts_query.rb"]
                   .slice(/^    scope =\n(?:      #.*\n)*      term\.empty\? .*\n/)
          expect(branch).to eq(<<-RUBY)
    scope =
      # No string or text column to match: a term matches nothing.
      term.empty? ? Post.all : Post.none
          RUBY
          replace = lambda do |query|
            drop_row_field.call(query).sub(/^    scope =\n      if term\.empty\?\n.*?^      end\n/m, branch)
          end
          answers = search_on_sqlite(args, paging, ["", "  ", "body", "%"], edit: replace)
          expect(answers).to eq([[{ "id" => 1, "published" => true }], [{ "id" => 1, "published" => true }], [], []])
        end
      end
    end

    # The request spec's locals and its `let` helpers have fixed names, so no
    # resource name makes one hide another (a local `json_request` record
    # hid a `json_request` helper).
    it "names no local of the request spec after the resource or a helper", :aggregate_failures do
      require "ripper"
      locals = lambda do |sexp, found = []|
        if sexp.is_a?(Array)
          found << sexp[1][1] if sexp[0] == :var_field && sexp[1].is_a?(Array) && sexp[1][0] == :@ident
          sexp.each { |child| locals.call(child, found) }
        end
        found
      end
      %w[JsonHeader JsonHeaders JsonRequest Record ValidAttribute ValidAttributes Body].each do |name|
        spec = written_files([name, "title:string"], {}, :rspec)
               .find { |path, _| path.start_with?("spec/requests/") }&.last
        expect(spec).not_to be_nil, name
        sexp = Ripper.sexp(spec)
        expect(sexp).not_to be_nil, "#{name}: the request spec does not parse"
        lets = spec.scan(/\blet\(:(\w+)\)/).flatten
        expect(lets).to include("json_headers", "valid_attributes")
        names = locals.call(sexp)
        expect(names).to contain_exactly("body", "record")
        expect(names & lets).to be_empty, name
      end
    end
  end
end
