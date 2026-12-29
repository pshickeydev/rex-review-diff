local record types
  record Stop
    file: string | nil
    old_start: number
    old_count: number
    new_start: number
    new_count: number
    adds: number
    dels: number
    text: {string}
    header: {string}
  end

  record PublicStop
    id: number
    ref: string
    file: string | nil
    old_start: number
    old_count: number
    new_start: number
    new_count: number
    adds: number
    dels: number
    text: string
  end

  record ParsedLabel
    base: string
    scope: string
    view: string
    generation: number
    digest: string
    refresh_error: boolean
    render_error: boolean
    pending: boolean
    is_revdiff: boolean
    state: string | nil
    block_id: string | nil
  end

  type ExecResult = Rex.ExecResult
  type ExecOptions = Rex.ExecOptions
  type StartOptions = Rex.StartOptions
  type StartResult = Rex.StartResult
  type Exec = Rex.Exec
  type CallOptions = Rex.CallOptions
  type CallResult = Rex.CallResult
  type SizeOptions = Rex.SizeOptions
  type TerminalSize = Rex.TerminalSize
  type Block = Rex.Block
  type Layer = Rex.Layer
  type Window = Rex.Window
  type View = Rex.View
  type ViewOptions = Rex.ViewOptions
  type SetBlockLabelOptions = Rex.SetBlockLabelOptions
  type SetBlockLabelResult = Rex.SetBlockLabelResult
  type ResizePaneOptions = Rex.ResizePaneOptions
  type LayoutOptions = Rex.LayoutOptions
  type LayoutBlock = Rex.LayoutBlock
  type NewSplitOptions = Rex.NewSplitOptions
  type NewSplitResult = Rex.NewSplitResult
  type Bounds = Rex.Bounds
  type NewLayerOptions = Rex.NewLayerOptions
  type NewLayerResult = Rex.NewLayerResult
  type WaitOptions = Rex.WaitOptions
  type Event = Rex.Event
  type EventContext = Rex.EventContext
  type DisownBlockOptions = Rex.DisownBlockOptions
  type Session = Rex.Session
  type Layout = Rex.Layout
  type Args = Rex.Args

  interface GitConfig
    toplevel: string | nil
    staged: boolean | nil
    rev: string | nil
    untracked: boolean | nil
  end

  type DiffConfig = GitConfig

  record Config is GitConfig
    toplevel: string
    staged: boolean
    label: string
    anchor_id: string | nil
    entrypoint: string
    stop: string | number | nil
    untracked: boolean
    display_scope: string | nil
  end

  record DiffOptions
    no_index: boolean | nil
    paths: {string} | nil
  end

  record CapturedDiff
    raw: string
    digest: string
  end

  enum Backend
    "less"
    "revdiff"
  end

  enum Mode
    "diff"
    "list"
    "render"
    "watch"
    "cleanup"
  end

  enum PagerStatus
    "live"
    "replaced"
  end

  record WatcherState
    review_id: string
    pagers: {string:PagerStatus}
    scope_id: string
    expected_scope: string
    stop: number | nil
    expected_view: string
    review_columns: number | nil
    render_retries: number
    stopping: boolean
    in_flight: boolean
  end

  record Manifest
    dir: string
    rev: string | nil
    staged: boolean
    untracked: boolean
    view: string
    generation: number
    digest: string
    total: number
    stops: {PublicStop}
    backend: Backend
    revdiff_available: boolean
    block_id: string | nil
    anchor_id: string | nil
    reused: boolean | nil
    annotated: boolean | nil
    annotations: string | nil
    exit_code: number | nil
  end

  record OpenRequest
    plain: string | nil
    scope_id: string
    view: string
    generation: number
    digest: string
    bin: string
  end

  record OpenResult
    backend: Backend
    annotated: boolean
    annotations: string
    exit_code: number
    block_id: string
  end
end

return types
