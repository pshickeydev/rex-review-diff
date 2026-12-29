global record Rex
  record ExecResult
    ok: boolean
    code: number
    stdout: string | nil
    stderr: string | nil
  end

  record ExecOptions
    cwd: string | nil
    stdin: string | nil
  end

  record StartOptions
    cwd: string | nil
    stdin: string | nil
    detach: boolean | nil
    stdout: boolean | nil
    stderr: boolean | nil
  end

  record StartResult
    pid: number | nil
    id: string | nil
  end

  record Exec
    metamethod __call: function(Exec, {string}, opts?: ExecOptions): ExecResult | nil, string | nil
    start: function({string}, opts?: StartOptions): StartResult | nil, string | nil
  end

  record CallOptions
    block_id: string | nil
    session_id: string | nil
  end

  record CallResult
    ok: boolean | nil
  end

  record SizeOptions
  end

  record TerminalSize
    columns: number
    rows: number | nil
  end

  record Block
    block_id: string
    label: string | nil
    size: function(Block, SizeOptions): TerminalSize | nil, string | nil
  end

  record Layer
    blocks: {Block} | nil
  end

  record Window
    window_id: string
    layers: {Layer} | nil
  end

  record View
    windows: {Window} | nil
  end

  record ViewOptions
  end

  record SetBlockLabelOptions
    block_id: string
    label: string
  end

  record SetBlockLabelResult
    ok: boolean | nil
  end

  record ResizePaneOptions
    before_block_id: string | nil
    after_block_id: string | nil
    direction: string
    ratio: number
  end

  record LayoutOptions
    command: {string} | nil
    cwd: string | nil
  end

  record LayoutBlock
    flavor: string
    options: LayoutOptions
    label: string | nil
  end

  record NewSplitOptions
    anchor_id: string | nil
    direction: string
    side: string
    ratio: number
    focus: boolean
    layout: LayoutBlock
  end

  record NewSplitResult
    block_ids: {string}
  end

  record Bounds
    x: number
    y: number
    w: number
    h: number
  end

  record NewLayerOptions
    window_id: string | nil
    bounds: Bounds
    focus: boolean
    layout: LayoutBlock
  end

  record NewLayerResult
    block_ids: {string} | nil
  end

  record WaitOptions
    block_id: string | nil
  end

  record Event
    block_id: string | nil
    exit_code: number | nil
  end

  record EventContext
    block_id: string | nil
  end

  record DisownBlockOptions
    block_ids: {string}
  end

  record Session
    view: function(ViewOptions): View | nil, string | nil
    set_block_label: function(SetBlockLabelOptions): SetBlockLabelResult | nil, string | nil
    resize_pane: function(ResizePaneOptions): CallResult | nil, string | nil
    new_split: function(NewSplitOptions): NewSplitResult | nil, string | nil
    disown_block: function(DisownBlockOptions): CallResult | nil, string | nil
    new_layer: function(NewLayerOptions): NewLayerResult | nil, string | nil
  end

  record Layout
    block: function(LayoutBlock): LayoutBlock
  end

  record Args
    label: string | number | nil
    dir: string | number | nil
    rev: string | number | nil
    staged: boolean | nil
    anchor: string | nil
    stop: string | number | nil
    untracked: boolean | nil
    display_scope: string | number | nil
    mode: string | nil
    generation: string | number | nil
    expected_digest: string | nil
    block: string | nil
    tmpdir: string | nil
  end

  session_id: string
  args: Args
  block_id: string | nil
  exec: Exec
  session: Session
  layout: Layout
  block: function(string): Block | nil
  call: function(string, CallOptions): CallResult | nil, string | nil
  log: function(string, string)
  sleep: function(number)
  wait: function(string, WaitOptions, number): Event | nil
  on: function(string, function(EventContext | nil, Event | nil))
  every: function(number, function())
  stop: function(number)
end

global rex: Rex

return rex
