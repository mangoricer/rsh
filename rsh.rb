#!/usr/bin/env ruby
require 'shellwords'
require 'io/console'

begin
  require 'reline'
  READER = Reline
rescue LoadError
  require 'readline'
  READER = Readline
end

class RubyShell
  class BreakLoop < StandardError
    attr_reader :levels

    def initialize(levels = 1)
      @levels = [levels, 1].max
      super()
    end
  end

  class ContinueLoop < StandardError
    attr_reader :levels

    def initialize(levels = 1)
      @levels = [levels, 1].max
      super()
    end
  end

  class ReturnFunc < StandardError
    attr_reader :code

    def initialize(code = 0)
      @code = code
      super()
    end
  end

  class ParameterError < StandardError; end

  BUILTINS = %w(cd exit export jobs fg alias unalias source history test [ true false break continue return read unset).freeze
  REDIR_OPS = %w(< > >> 2> 2>> 2>&1 <<< << <<-).freeze
  RC_FILE = File.join(Dir.home, '.rshrc').freeze
  HISTORY_FILE = File.join(Dir.home, '.rsh_history').freeze
  MAX_HISTORY = 1000

  def initialize(interactive: true, shared_state: nil)
    @interactive = interactive
    @jobs = {}
    @next_job_id = 1
    @aliases = shared_state ? shared_state[:aliases] : {}
    @functions = shared_state ? shared_state[:functions] : {}
    @local_vars = shared_state ? shared_state[:local_vars] : {}
    @last_exit_code = 0
    @positional_args = shared_state ? shared_state[:positional_args] : []
    @loop_depth = 0
    @func_depth = 0

    if @interactive
      Signal.trap('INT') { puts }
      setup_completion
      load_history
      load_rc_file(RC_FILE)
    end
  end

  def run
    buffer = +''
    loop do
      reap_background_jobs
      prompt = buffer.empty? ? build_prompt : colorize('> ', '1;33')
      line = READER.readline(prompt, false)

      break if line.nil?

      next if buffer.empty? && line.strip.empty?

      buffer << (buffer.empty? ? '' : "\n") << line

      next unless blocks_balanced?(buffer)

      full_input = buffer.strip
      buffer = +''
      next if full_input.empty?

      add_to_history(full_input.gsub("\n", '; '))
      execute_source(full_input)
    end
  ensure
    save_history if @interactive
  end

  def run_script(path, script_args = [])
    unless File.exist?(path)
      warn "rsh: #{path}: Нет такого файла или каталога"
      return 127
    end

    if File.directory?(path)
      warn "rsh: #{path}: Это каталог"
      return 126
    end

    @positional_args = [path] + script_args
    content = File.read(path)
    execute_source(content)
    @last_exit_code
  rescue SystemCallError => e
    warn "rsh: ошибка чтения #{path}: #{e.message}"
    1
  end

#__________________________________
# prompt
#__________________________________ 

  ANSI_COLORS = {
    'black' => '30', 'red' => '31', 'green' => '32', 'yellow' => '33',
    'blue' => '34', 'magenta' => '35', 'cyan' => '36', 'white' => '37',
    'gray' => '90', 'bright_red' => '91', 'bright_green' => '92',
    'bright_yellow' => '93', 'bright_blue' => '94',
    'bright_magenta' => '95', 'bright_cyan' => '96', 'bright_white' => '97'
  }.freeze

  def resolve_color(name_or_code, fallback)
    raw = get_config('RSH_COLOR_' + name_or_code, fallback).to_s.strip
    return '' if raw == 'none' || raw.empty?

    bold = raw.sub!(/\Abold[_:]/, '') ? '1;' : ''
    code = ANSI_COLORS[raw.downcase] || raw
    "#{bold}#{code}"
  end

  def get_config(key, default = nil)
    if @local_vars.key?(key)
      @local_vars[key]
    elsif ENV.key?(key)
      ENV[key]
    else
      default
    end
  end

  def colorize(text, code)
    return text if code.nil? || code.empty?

    "\001\e[#{code}m\002#{text}\001\e[0m\002"
  end

def build_prompt
  template = get_config("RSH_PROMPT", "{user}:{dir}{git} {status} ")

  user_str = colorize(ENV["USER"] || "user", resolve_color("USER", "bold_green"))
  host_str = colorize(`hostname -s 2>/dev/null`.strip, resolve_color("HOST", "cyan"))
  dir_str  = colorize(Dir.pwd.sub(Dir.home, "~"), resolve_color("DIR", "bold_blue"))
  time_str = colorize(Time.now.strftime("%H:%M"), resolve_color("TIME", "gray"))

  git_str = ""
  if (git = git_info)
    dirty_mark = git[:dirty] ? get_config("RSH_GIT_DIRTY_MARK", "*") : ""
    git_fmt = get_config("RSH_GIT_FORMAT", " git:({branch}{dirty})")
    raw_git = git_fmt.gsub("{branch}", git[:branch]).gsub("{dirty}", dirty_mark)
    git_color = git[:dirty] ? resolve_color("GIT_DIRTY", "yellow") : resolve_color("GIT_CLEAN", "magenta")
    git_str = colorize(raw_git, git_color)
  end

  ok_sym  = get_config("RSH_STATUS_OK", "➜")
  err_sym = get_config("RSH_STATUS_ERR", "➜")
  status_str = if @last_exit_code.zero?
                 colorize(ok_sym, resolve_color("OK", "bold_green"))
               else
                 colorize(err_sym, resolve_color("ERR", "bold_red"))
               end

  template
    .gsub("{user}", user_str)
    .gsub("{host}", host_str)
    .gsub("{dir}", dir_str)
    .gsub("{git}", git_str)
    .gsub("{status}", status_str)
    .gsub("{time}", time_str)
    .gsub("{code}", @last_exit_code.to_s)
    .gsub("\n", "
")
end

def git_info
  curr = Dir.pwd
  git_dir = nil

  loop do
    candidate = File.join(curr, ".git")
    if File.directory?(candidate)
      git_dir = candidate
      break
    elsif File.file?(candidate)
      content = File.read(candidate).strip
      if content.start_with?("gitdir:")
        target = content.sub("gitdir:", "").strip
        git_dir = File.expand_path(target, curr)
        break
      end
    end

    parent = File.dirname(curr)
    break if parent == curr

    curr = parent
  end

  return nil unless git_dir && File.exist?(File.join(git_dir, "HEAD"))

  head = File.read(File.join(git_dir, "HEAD")).strip
  branch = if head.start_with?("ref: refs/heads/")
             head.sub("ref: refs/heads/", "")
           else
             head[0, 7]
           end

  dirty = !`git status --porcelain 2>/dev/null`.empty?
  { branch: branch, dirty: dirty }
rescue StandardError
  nil
end

  def lookup_var(name)
    case name
    when '?'
      [true, @last_exit_code.to_s]
    when '@'
      args = @positional_args[1..].to_a
      [args.any?, args.join(' ')]
    when '#'
      [true, [@positional_args.length - 1, 0].max.to_s]
    when /\A\d+\z/
      idx = name.to_i
      idx < @positional_args.length ? [true, @positional_args[idx].to_s] : [false, nil]
    else
      if @local_vars.key?(name)
        [true, @local_vars[name].to_s]
      elsif ENV.key?(name)
        [true, ENV[name].to_s]
      else
        [false, nil]
      end
    end
  end

  def extract_brace_param(str, start_idx)
    depth = 1
    quote = nil
    i = start_idx
    content = +''

    while i < str.length
      ch = str[i]
      if quote
        if ch == '\\' && quote == '"' && i + 1 < str.length
          content << str[i, 2]
          i += 2
          next
        elsif ch == quote
          quote = nil
        end
        content << ch
        i += 1
      else
        if ch == '\\' && i + 1 < str.length
          content << str[i, 2]
          i += 2
        elsif ch == '"' || ch == "'"
          quote = ch
          content << ch
          i += 1
        elsif ch == '{'
          depth += 1
          content << ch
          i += 1
        elsif ch == '}'
          depth -= 1
          return [content, i + 1] if depth.zero?

          content << ch
          i += 1
        else
          content << ch
          i += 1
        end
      end
    end

    raise ArgumentError, 'незакрытая подстановка параметра ${...}'
  end

  def evaluate_brace_param(expr)
    raise ArgumentError, 'пустая подстановка ${}' if expr.empty?

    if expr.start_with?('#') && expr.length > 1
      name = expr[1..]
      raise ArgumentError, "${#{expr}}: недопустимая подстановка" unless valid_param_name?(name)

      _, val = lookup_var(name)
      return val.to_s.length.to_s
    end

    match = expr.match(/\A([a-zA-Z_][a-zA-Z0-9_]*|\d+|\?|@|#)(?:(:?)([-=+?])(.*))?\z/m)
    raise ArgumentError, "${#{expr}}: недопустимая подстановка" unless match

    name = match[1]
    colon = match[2] == ':'
    op = match[3]
    word = match[4]

    is_set, val = lookup_var(name)
    is_non_empty = is_set && !val.empty?
    condition_met = colon ? is_non_empty : is_set

    return (is_set ? val : '') if op.nil?

    case op
    when '-'
      condition_met ? val : expand_variables(word)
    when '='
      if condition_met
        val
      else
        raise ParameterError, "нельзя присвоить значение специальному параметру '#{name}'" unless name =~ /\A[a-zA-Z_][a-zA-Z0-9_]*\z/

        resolved = expand_variables(word)
        set_variable(name, resolved)
        resolved
      end
    when '+'
      condition_met ? expand_variables(word) : ''
    when '?'
      if condition_met
        val
      else
        msg = word.empty? ? 'параметр не задан или пуст' : expand_variables(word)
        raise ParameterError, "#{name}: #{msg}"
      end
    end
  end

  def valid_param_name?(name)
    name =~ /\A([a-zA-Z_][a-zA-Z0-9_]*|\d+|\?|@|#)\z/
  end

  def extract_double_paren(str, start_idx)
    depth = 1
    i = start_idx
    expr = +''

    while i < str.length
      if str[i] == '(' && str[i + 1] == '('
        depth += 1
        expr << '(('
        i += 2
      elsif str[i] == ')' && str[i + 1] == ')'
        depth -= 1
        return [expr, i + 2] if depth.zero?

        expr << '))'
        i += 2
      else
        expr << str[i]
        i += 1
      end
    end

    raise ArgumentError, 'незакрытое арифметическое выражение $((...))'
  end

#__________________________________
#evaluate
#__________________________________
  
  def evaluate_arithmetic(expr)
    expanded = expand_variables(expr)
    expanded = expanded.gsub(/\b([a-zA-Z_][a-zA-Z0-9_]*)\b/) do
      name = $1
      _, val = lookup_var(name)
      val.to_s.strip.empty? ? '0' : val.to_i.to_s
    end

    tokens = expanded.scan(/\d+|\*\*|[+\-*\/%()]|\S/)
    raise ArgumentError, 'пустое арифметическое выражение' if tokens.empty?

    pos = 0

    parse_expr = nil
    parse_term = nil
    parse_power = nil
    parse_unary = nil
    parse_primary = nil

    parse_expr = lambda do
      left = parse_term.call
      while pos < tokens.size && %w[+ -].include?(tokens[pos])
        op = tokens[pos]
        pos += 1
        right = parse_term.call
        left = (op == '+' ? left + right : left - right)
      end
      left
    end

    parse_term = lambda do
      left = parse_power.call
      while pos < tokens.size && %w[* / %].include?(tokens[pos])
        op = tokens[pos]
        pos += 1
        right = parse_power.call
        raise ZeroDivisionError, 'деление на ноль' if %w[/ %].include?(op) && right.zero?

        left = case op
               when '*' then left * right
               when '/' then left / right
               when '%' then left % right
               end
      end
      left
    end

    parse_power = lambda do
      base = parse_unary.call
      if pos < tokens.size && tokens[pos] == '**'
        pos += 1
        exp = parse_power.call
        base**exp
      else
        base
      end
    end

    parse_unary = lambda do
      if pos < tokens.size && tokens[pos] == '+'
        pos += 1
        parse_unary.call
      elsif pos < tokens.size && tokens[pos] == '-'
        pos += 1
        -parse_unary.call
      else
        parse_primary.call
      end
    end

    parse_primary = lambda do
      tok = tokens[pos]
      raise ArgumentError, "ожидалось число в выражении '#{expr}'" if tok.nil?

      if tok == '('
        pos += 1
        val = parse_expr.call
        raise ArgumentError, "ожидалась ')' в выражении '#{expr}'" unless tokens[pos] == ')'

        pos += 1
        val
      elsif tok =~ /\A\d+\z/
        pos += 1
        tok.to_i
      else
        raise ArgumentError, "недопустимый токен '#{tok}' в выражении '#{expr}'"
      end
    end

    result = parse_expr.call
    raise ArgumentError, "лишний токен '#{tokens[pos]}' в выражении '#{expr}'" if pos < tokens.size

    result.to_s
  rescue ZeroDivisionError => e
    puts "rsh: арифметическая ошибка: #{e.message}"
    '0'
  end

  def expand_command_substitutions(str)
    res = +''
    i = 0

    while i < str.length
      if str[i] == '\\' && i + 1 < str.length
        res << str[i, 2]
        i += 2
      elsif str[i] == '$' && str[i + 1] == '{'
        expr, next_idx = extract_brace_param(str, i + 2)
        res << evaluate_brace_param(expr)
        i = next_idx
      elsif str[i] == '$' && str[i + 1] == '(' && str[i + 2] == '('
        expr, next_idx = extract_double_paren(str, i + 3)
        res << evaluate_arithmetic(expr)
        i = next_idx
      elsif str[i] == '$' && str[i + 1] == '('
        cmd, next_idx = extract_dollar_paren(str, i + 2)
        res << capture_command_output(cmd)
        i = next_idx
      elsif str[i] == '`'
        cmd, next_idx = extract_backtick(str, i + 1)
        res << capture_command_output(cmd)
        i = next_idx
      else
        res << str[i]
        i += 1
      end
    end

    res
  end

  def extract_dollar_paren(str, start_idx)
    depth = 1
    quote = nil
    i = start_idx
    cmd = +''

    while i < str.length
      ch = str[i]
      if quote
        if ch == '\\' && quote == '"' && i + 1 < str.length
          cmd << str[i, 2]
          i += 2
          next
        elsif ch == quote
          quote = nil
        end
        cmd << ch
        i += 1
      else
        if ch == '\\' && i + 1 < str.length
          cmd << str[i, 2]
          i += 2
        elsif ch == '"' || ch == "'"
          quote = ch
          cmd << ch
          i += 1
        elsif ch == '('
          depth += 1
          cmd << ch
          i += 1
        elsif ch == ')'
          depth -= 1
          return [cmd, i + 1] if depth.zero?

          cmd << ch
          i += 1
        else
          cmd << ch
          i += 1
        end
      end
    end

    raise ArgumentError, 'незакрытая подстановка команды $(...)'
  end

  def extract_backtick(str, start_idx)
    i = start_idx
    cmd = +''

    while i < str.length
      if str[i] == '\\' && (str[i + 1] == '`' || str[i + 1] == '\\' || str[i + 1] == '$')
        cmd << str[i + 1]
        i += 2
      elsif str[i] == '`'
        return [cmd, i + 1]
      else
        cmd << str[i]
        i += 1
      end
    end

    raise ArgumentError, 'незакрытые обратные кавычки `...`'
  end

  def capture_command_output(cmd)
    read_io, write_io = IO.pipe
    saved_stdout = $stdout.dup
    $stdout.reopen(write_io)

    subshell = RubyShell.new(
      interactive: false,
      shared_state: {
        aliases: @aliases,
        functions: @functions,
        local_vars: @local_vars.dup,
        positional_args: @positional_args
      }
    )
    @last_exit_code = subshell.run_command_string(cmd)
  ensure
    $stdout.flush
    $stdout.reopen(saved_stdout)
    saved_stdout&.close
    write_io&.close
    output = read_io&.read.to_s
    read_io&.close
    return output.sub(/\n+\z/, '')
  end

  def expand_variables(str)
    res = expand_command_substitutions(str)
    res.gsub(/\$([a-zA-Z_][a-zA-Z0-9_]*|\d+|\?|@|#)/) do
      _, val = lookup_var($1)
      val.to_s
    end
  end

  def blocks_balanced?(text)
    tokens = tokenize(text)
    depth = 0
    tokens.each do |tok|
      if tok[:type] == :word && !tok[:quoted]
        case tok[:value]
        when 'if', 'for', 'while'
          depth += 1
        when 'fi', 'done'
          depth -= 1
        end
      elsif tok[:type] == :op
        case tok[:value]
        when '{'
          depth += 1
        when '}'
          depth -= 1
        end
      end
    end
    depth <= 0
  rescue ArgumentError
    false
  end

  def tokenize(text)
    tokens = []
    current = +''
    in_token = false
    was_quoted = false
    single_quoted = false
    quote = nil
    pending_heredocs = []
    i = 0

    flush_word = lambda do
      if in_token
        tok = {
          type: :word,
          value: current,
          quoted: was_quoted,
          single_quoted: single_quoted
        }
        tokens << tok
        if tokens.size >= 2 && tokens[-2][:type] == :op && %w[<< <<-].include?(tokens[-2][:value])
          pending_heredocs << {
            token: tok,
            delimiter: tok[:value],
            strip_tabs: tokens[-2][:value] == '<<-',
            expand: !tok[:quoted]
          }
        end
        current = +''
        in_token = false
        was_quoted = false
        single_quoted = false
      end
    end

    while i < text.length
      ch = text[i]
      nxt = text[i + 1]

      if quote != "'" && ch == '$' && nxt == '{'
        expr, next_idx = extract_brace_param(text, i + 2)
        current << "${#{expr}}"
        in_token = true
        i = next_idx
        next
      end

      if quote != "'" && ch == '$' && nxt == '(' && text[i + 2] == '('
        expr, next_idx = extract_double_paren(text, i + 3)
        current << "$((#{expr}))"
        in_token = true
        i = next_idx
        next
      end

      if quote != "'" && ch == '$' && nxt == '('
        cmd, next_idx = extract_dollar_paren(text, i + 2)
        current << "$(#{cmd})"
        in_token = true
        i = next_idx
        next
      end

      if quote != "'" && ch == '`'
        cmd, next_idx = extract_backtick(text, i + 1)
        current << "`#{cmd}`"
        in_token = true
        i = next_idx
        next
      end

      if quote
        if ch == '\\' && quote == '"' && nxt
          current << nxt
          i += 2
          next
        elsif ch == quote
          quote = nil
        else
          current << ch
        end
        in_token = true
        was_quoted = true
        single_quoted = true if quote == "'" || (ch == "'" && single_quoted)
        i += 1
      else
        if ch == '\\' && nxt
          current << nxt
          in_token = true
          was_quoted = true
          i += 2
        elsif ch == '"' || ch == "'"
          quote = ch
          in_token = true
          was_quoted = true
          single_quoted = true if ch == "'"
          i += 1
        elsif ch == '#' && !in_token
          i += 1 while i < text.length && text[i] != "\n"
        elsif ch == "\n"
          flush_word.call
          i += 1

          until pending_heredocs.empty?
            hd = pending_heredocs.shift
            body = +''
            found = false

            while i < text.length
              nl_idx = text.index("\n", i)
              line_end = nl_idx ? nl_idx : text.length
              raw_line = text[i...line_end]
              i = nl_idx ? nl_idx + 1 : text.length

              cmp_line = hd[:strip_tabs] ? raw_line.sub(/\A\t+/, '') : raw_line
              if cmp_line == hd[:delimiter]
                found = true
                break
              end

              body << cmp_line << "\n"
            end

            raise ArgumentError, "незакрытый here-document (ожидался '#{hd[:delimiter]}')" unless found

            hd[:token][:heredoc_body] = body
            hd[:token][:heredoc_expand] = hd[:expand]
          end

          tokens << { type: :op, value: ';' } unless tokens.last == { type: :op, value: ';' }
        elsif ch =~ /[ \t\r]/
          flush_word.call
          i += 1
        elsif !in_token && text[i, 4] == '2>&1'
          tokens << { type: :op, value: '2>&1' }
          i += 4
        elsif !in_token && text[i, 3] == '2>>'
          tokens << { type: :op, value: '2>>' }
          i += 3
        elsif !in_token && text[i, 2] == '2>'
          tokens << { type: :op, value: '2>' }
          i += 2
        elsif text[i, 3] == '<<<'
          flush_word.call
          tokens << { type: :op, value: '<<<' }
          i += 3
        elsif text[i, 3] == '<<-'
          flush_word.call
          tokens << { type: :op, value: '<<-' }
          i += 3
        elsif text[i, 2] == '<<'
          flush_word.call
          tokens << { type: :op, value: '<<' }
          i += 2
        elsif (ch == '&' && nxt == '&') || (ch == '|' && nxt == '|') || (ch == '>' && nxt == '>') || (ch == '(' && nxt == ')')
          flush_word.call
          tokens << { type: :op, value: ch + nxt }
          i += 2
        elsif %w[| ; & > < { }].include?(ch)
          flush_word.call
          tokens << { type: :op, value: ch }
          i += 1
        else
          current << ch
          in_token = true
          i += 1
        end
      end
    end

    raise ArgumentError, "незакрытая кавычка #{quote}" if quote

    flush_word.call
    raise ArgumentError, "незакрытый here-document (ожидался '#{pending_heredocs.first[:delimiter]}')" unless pending_heredocs.empty?

    tokens
  end
  def build_string_input_io(text)
    read_io, write_io = IO.pipe
    Thread.new do
      write_io.write(text)
    rescue StandardError
      nil
    ensure
      write_io.close unless write_io.closed?
    end
    read_io
  end

  def execute_source(source_text)
    tokens = tokenize(source_text)
    return if tokens.empty?

    ast = parse_program(tokens)
    eval_nodes(ast)
  rescue ParameterError => e
    warn "rsh: #{e.message}"
    @last_exit_code = 1
  rescue ReturnFunc
    puts 'rsh: return: допустимо только внутри функции'
    @last_exit_code = 1
  rescue BreakLoop, ContinueLoop
    puts 'rsh: break/continue: допустимо только внутри цикла'
    @last_exit_code = 1
  rescue ArgumentError => e
    puts "rsh: ошибка синтаксиса: #{e.message}"
    @last_exit_code = 2
  end

  def keyword?(tok, *names)
    tok && tok[:type] == :word && !tok[:quoted] && names.include?(tok[:value])
  end

  def op?(tok, *values)
    tok && tok[:type] == :op && values.include?(tok[:value])
  end

  def sep?(tok)
    op?(tok, ';')
  end

  def function_def_at?(tokens, idx)
    tok = tokens[idx]
    return false unless tok && tok[:type] == :word && !tok[:quoted]

    if tok[:value] == 'function'
      name_tok = tokens[idx + 1]
      return name_tok && name_tok[:type] == :word && name_tok[:value] =~ /\A[a-zA-Z_][a-zA-Z0-9_]*\z/
    end

    tok[:value] =~ /\A[a-zA-Z_][a-zA-Z0-9_]*\z/ && op?(tokens[idx + 1], '()')
  end

  def parse_trailing_redirections(tokens, idx)
    redir_tokens = []
    while idx < tokens.size && op?(tokens[idx], *REDIR_OPS)
      op_tok = tokens[idx]
      redir_tokens << op_tok
      idx += 1
      if op_tok[:value] != '2>&1'
        target_tok = tokens[idx]
        raise ArgumentError, "ожидался операнд после #{op_tok[:value]}" unless target_tok && target_tok[:type] == :word

        redir_tokens << target_tok
        idx += 1
      end
    end
    [redir_tokens, idx]
  end

#__________________________________
#parse
#__________________________________

  def parse_program(tokens, idx = 0, stop_keywords: [], stop_ops: [])
    nodes = []

    while idx < tokens.size
      idx += 1 while idx < tokens.size && sep?(tokens[idx])
      break if idx >= tokens.size
      break if keyword?(tokens[idx], *stop_keywords)
      break if op?(tokens[idx], *stop_ops)

      if function_def_at?(tokens, idx)
        node, idx = parse_function_def(tokens, idx)
        nodes << node
      elsif keyword?(tokens[idx], 'if')
        node, idx = parse_if(tokens, idx)
        nodes << node
      elsif keyword?(tokens[idx], 'for')
        node, idx = parse_for(tokens, idx)
        nodes << node
      elsif keyword?(tokens[idx], 'while')
        node, idx = parse_while(tokens, idx)
        nodes << node
      elsif op?(tokens[idx], '{')
        node, idx = parse_group_block(tokens, idx)
        nodes << node
      else
        cmd_tokens = []
        while idx < tokens.size && !sep?(tokens[idx]) &&
              !keyword?(tokens[idx], *stop_keywords) && !op?(tokens[idx], *stop_ops)
          cmd_tokens << tokens[idx]
          idx += 1
        end
        nodes << { type: :command_list, tokens: cmd_tokens } unless cmd_tokens.empty?
      end
    end

    [nodes, idx]
  end

  def parse_group_block(tokens, idx)
    idx += 1
    body_nodes, idx = parse_program(tokens, idx, stop_ops: %w[}])
    raise ArgumentError, "ожидалась закрывающая скобка '}' для группы команд" unless op?(tokens[idx], '}')

    idx += 1
    redirs, idx = parse_trailing_redirections(tokens, idx)
    [{ type: :group, body: body_nodes, redirs: redirs }, idx]
  end

  def parse_function_def(tokens, idx)
    if keyword?(tokens[idx], 'function')
      idx += 1
      name_tok = tokens[idx]
      raise ArgumentError, "ожидалось имя функции после 'function'" unless name_tok && name_tok[:type] == :word

      func_name = name_tok[:value]
      idx += 1
      idx += 1 if op?(tokens[idx], '()')
    else
      func_name = tokens[idx][:value]
      idx += 2
    end

    idx += 1 while idx < tokens.size && sep?(tokens[idx])
    raise ArgumentError, "ожидалась открывающая скобка '{' в объявлении функции #{func_name}" unless op?(tokens[idx], '{')

    idx += 1
    body_nodes, idx = parse_program(tokens, idx, stop_ops: %w[}])
    raise ArgumentError, "ожидалась закрывающая скобка '}' для функции #{func_name}" unless op?(tokens[idx], '}')

    idx += 1
    redirs, idx = parse_trailing_redirections(tokens, idx)
    [{ type: :function_def, name: func_name, body: body_nodes, redirs: redirs }, idx]
  end

  def parse_if(tokens, idx)
    idx += 1
    branches = []

    loop do
      cond_nodes, idx = parse_program(tokens, idx, stop_keywords: %w[then])
      raise ArgumentError, "ожидалось 'then' в конструкции if" unless keyword?(tokens[idx], 'then')
      idx += 1

      body_nodes, idx = parse_program(tokens, idx, stop_keywords: %w[elif else fi])
      branches << { condition: cond_nodes, body: body_nodes }

      if keyword?(tokens[idx], 'elif')
        idx += 1
        next
      elsif keyword?(tokens[idx], 'else')
        idx += 1
        else_nodes, idx = parse_program(tokens, idx, stop_keywords: %w[fi])
        raise ArgumentError, "ожидалось 'fi' для закрытия if" unless keyword?(tokens[idx], 'fi')
        idx += 1
        redirs, idx = parse_trailing_redirections(tokens, idx)
        return [{ type: :if, branches: branches, else_body: else_nodes, redirs: redirs }, idx]
      elsif keyword?(tokens[idx], 'fi')
        idx += 1
        redirs, idx = parse_trailing_redirections(tokens, idx)
        return [{ type: :if, branches: branches, else_body: [], redirs: redirs }, idx]
      else
        raise ArgumentError, "незакрытый блок 'if' (ожидалось 'fi')"
      end
    end
  end

  def parse_for(tokens, idx)
    idx += 1
    var_tok = tokens[idx]
    raise ArgumentError, "ожидалось имя переменной после 'for'" unless var_tok && var_tok[:type] == :word
    var_name = var_tok[:value]
    idx += 1

    items = []
    if keyword?(tokens[idx], 'in')
      idx += 1
      while idx < tokens.size && !sep?(tokens[idx]) && !keyword?(tokens[idx], 'do')
        items << tokens[idx]
        idx += 1
      end
    end

    idx += 1 while idx < tokens.size && sep?(tokens[idx])
    raise ArgumentError, "ожидалось 'do' в цикле for" unless keyword?(tokens[idx], 'do')
    idx += 1

    body_nodes, idx = parse_program(tokens, idx, stop_keywords: %w[done])
    raise ArgumentError, "ожидалось 'done' для закрытия цикла for" unless keyword?(tokens[idx], 'done')
    idx += 1

    redirs, idx = parse_trailing_redirections(tokens, idx)
    [{ type: :for, var: var_name, items: items, body: body_nodes, redirs: redirs }, idx]
  end

  def parse_while(tokens, idx)
    idx += 1
    cond_nodes, idx = parse_program(tokens, idx, stop_keywords: %w[do])
    raise ArgumentError, "ожидалось 'do' в цикле while" unless keyword?(tokens[idx], 'do')
    idx += 1

    body_nodes, idx = parse_program(tokens, idx, stop_keywords: %w[done])
    raise ArgumentError, "ожидалось 'done' для закрытия цикла while" unless keyword?(tokens[idx], 'done')
    idx += 1

    redirs, idx = parse_trailing_redirections(tokens, idx)
    [{ type: :while, condition: cond_nodes, body: body_nodes, redirs: redirs }, idx]
  end


#__________________________________
#parse-end
#__________________________________



  def with_block_redirections(redir_tokens)
    return yield if redir_tokens.nil? || redir_tokens.empty?

    expanded_tokens = expand_tokens_variables(redir_tokens, split_unquoted: false)
    _, spawn_opts, temp_ios = extract_redirections(expanded_tokens)

    saved_in = $stdin.dup
    saved_out = $stdout.dup
    saved_err = $stderr.dup
    opened_files = []

    begin
      if spawn_opts[:in].is_a?(Array)
        f = File.open(*spawn_opts[:in])
        opened_files << f
        $stdin.reopen(f)
      elsif spawn_opts[:in].is_a?(IO)
        $stdin.reopen(spawn_opts[:in])
      end

      if spawn_opts[:out].is_a?(Array)
        f = File.open(*spawn_opts[:out])
        opened_files << f
        $stdout.reopen(f)
      end

      if spawn_opts[:err].is_a?(Array)
        f = File.open(*spawn_opts[:err])
        opened_files << f
        $stderr.reopen(f)
      elsif spawn_opts[:err] == [:child, :out]
        $stderr.reopen($stdout)
      end

      yield
    ensure
      $stdout.flush
      $stderr.flush
      $stdin.reopen(saved_in)
      $stdout.reopen(saved_out)
      $stderr.reopen(saved_err)
      saved_in.close
      saved_out.close
      saved_err.close
      opened_files.each { |f| f.close unless f.closed? }
      temp_ios.each { |io| io.close unless io.closed? }
    end
  rescue Errno::ENOENT, Errno::EACCES => e
    puts "rsh: ошибка перенаправления: #{e.message}"
    @last_exit_code = 1
  end

  def eval_nodes(nodes_or_tuple)
    nodes = nodes_or_tuple.is_a?(Array) && nodes_or_tuple[0].is_a?(Array) ? nodes_or_tuple[0] : nodes_or_tuple
    nodes.each do |node|
      case node[:type]
      when :function_def
        @functions[node[:name]] = { body: node[:body], redirs: node[:redirs] }
        @last_exit_code = 0
      when :command_list
        execute_tokens(node[:tokens])
      when :group
        with_block_redirections(node[:redirs]) { eval_nodes(node[:body]) }
      when :if
        with_block_redirections(node[:redirs]) { eval_if(node) }
      when :for
        with_block_redirections(node[:redirs]) { eval_for(node) }
      when :while
        with_block_redirections(node[:redirs]) { eval_while(node) }
      end
    end
  end

  def call_function(name, args, call_redirs = [])
    func = @functions[name]
    saved_args = @positional_args
    @positional_args = [saved_args[0] || name] + args
    @func_depth += 1

    begin
      with_block_redirections(func[:redirs]) do
        with_block_redirections(call_redirs) do
          eval_nodes(func[:body])
        end
      end
      @last_exit_code
    rescue ReturnFunc => e
      @last_exit_code = e.code
    ensure
      @func_depth -= 1
      @positional_args = saved_args
    end
  end

  def eval_if(node)
    node[:branches].each do |branch|
      eval_nodes(branch[:condition])
      if @last_exit_code.zero?
        eval_nodes(branch[:body])
        return
      end
    end
    eval_nodes(node[:else_body]) unless node[:else_body].empty?
  end

  def eval_for(node)
    expanded_items = expand_tokens_variables(node[:items], split_unquoted: true)
    expanded_items = expand_globs(expanded_items)

    @loop_depth += 1
    begin
      expanded_items.each do |item_tok|
        @local_vars[node[:var]] = item_tok[:value]
        begin
          eval_nodes(node[:body])
        rescue ContinueLoop => e
          raise ContinueLoop.new(e.levels - 1) if e.levels > 1

          next
        rescue BreakLoop => e
          raise BreakLoop.new(e.levels - 1) if e.levels > 1

          break
        end
      end
    ensure
      @loop_depth -= 1
    end
  end

  def eval_while(node)
    @loop_depth += 1
    begin
      loop do
        eval_nodes(node[:condition])
        break unless @last_exit_code.zero?

        begin
          eval_nodes(node[:body])
        rescue ContinueLoop => e
          raise ContinueLoop.new(e.levels - 1) if e.levels > 1

          next
        rescue BreakLoop => e
          raise BreakLoop.new(e.levels - 1) if e.levels > 1

          break
        end
      end
    ensure
      @loop_depth -= 1
    end
    @last_exit_code = 0
  end

  def expand_tokens_variables(tokens, split_unquoted: false)
    tokens.flat_map do |tok|
      if tok[:type] == :word
        updated = tok.dup

        if updated[:heredoc_body] && updated[:heredoc_expand]
          updated[:heredoc_body] = expand_variables(updated[:heredoc_body])
        end

        if !updated[:single_quoted]
          expanded = expand_variables(updated[:value])
          if split_unquoted && !updated[:quoted]
            expanded.split(/\s+/).reject(&:empty?).map do |part|
              { type: :word, value: part, quoted: false, single_quoted: false }
            end
          else
            updated[:value] = expanded
            [updated]
          end
        else
          [updated]
        end
      else
        [tok]
      end
    end
  end

  def execute_tokens(raw_tokens)
    tokens = expand_tokens_variables(raw_tokens, split_unquoted: false)
    return if tokens.empty?

    chain = parse_chain(tokens)

    chain.each do |step|
      case step[:operator]
      when '&&'
        next unless @last_exit_code.zero?
      when '||'
        next if @last_exit_code.zero?
      end

      step_tokens = step[:tokens]
      next if step_tokens.empty?

      background = false
      if step_tokens.last == { type: :op, value: '&' }
        background = true
        step_tokens = step_tokens[0...-1]
      end

      next if step_tokens.empty?

      raw_cmd = step_tokens.map { |t| t[:value] }.join(' ')
      commands = split_pipes(step_tokens)
      next if commands.empty?

      commands.map! do |cmd_tokens|
        with_aliases = expand_alias(cmd_tokens)
        expand_globs(with_aliases)
      end

      @last_exit_code = if commands.size == 1
                          run_single_command(commands.first, background, raw_cmd)
                        else
                          run_pipeline(commands, background, raw_cmd)
                        end
    end
  end

  def handle_read(args, spawn_opts)
    prompt = nil
    silent = false
    raw_mode = false
    var_names = []
    i = 0

    while i < args.size
      case args[i]
      when '-p'
        if args[i + 1].nil?
          puts 'rsh: read: -p: требуется аргумент'
          return 2
        end
        prompt = args[i + 1]
        i += 2
      when '-s'
        silent = true
        i += 1
      when '-r'
        raw_mode = true
        i += 1
      else
        var_names << args[i]
        i += 1
      end
    end

    var_names << 'REPLY' if var_names.empty?

    var_names.each do |name|
      unless name =~ /\A[a-zA-Z_][a-zA-Z0-9_]*\z/
        puts "rsh: read: '#{name}': недопустимый идентификатор"
        return 1
      end
    end

    input_io = nil
    opened_file = false

    if spawn_opts[:in].is_a?(Array)
      input_io = File.open(*spawn_opts[:in])
      opened_file = true
    elsif spawn_opts[:in].respond_to?(:gets)
      input_io = spawn_opts[:in]
    else
      input_io = $stdin
    end

    begin
      if prompt && input_io.tty?
        $stdout.print(prompt)
      $stdout.flush
      end

      line = if silent && input_io.tty?
               val = input_io.noecho(&:gets)
               $stdout.puts
               val
             else
               input_io.gets
             end

      return 1 if line.nil?

      line = line.chomp
      line = line.gsub(/\\(.)/, '\1') unless raw_mode

      if var_names.size == 1
        set_variable(var_names.first, line)
      else
        parts = line.strip.split(/\s+/, var_names.size)
        var_names.each_with_index do |name, idx|
          set_variable(name, parts[idx] || '')
        end
      end

      0
    rescue Interrupt
      puts
      130
    ensure
      input_io.close if opened_file && input_io
    end
  end

  def set_variable(name, value)
    if ENV.key?(name)
      ENV[name] = value
    else
      @local_vars[name] = value
    end
  end

  def assignment_command?(cmd_tokens)
    return false if cmd_tokens.empty?

    cmd_tokens.all? do |tok|
      tok[:type] == :word && tok[:value] =~ /\A[a-zA-Z_][a-zA-Z0-9_]*=.*\z/m
    end
  end

  def handle_assignments(args)
    args.each do |arg|
      name, val = arg.split('=', 2)
      set_variable(name, val)
    end
    0
  end

  def handle_unset(args)
    if args.empty?
      puts 'rsh: unset: укажите имя переменной'
      return 1
    end

    args.each do |name|
      @local_vars.delete(name)
      ENV.delete(name)
    end
    0
  end

  def handle_test(args, bracket_mode: false)
    if bracket_mode
      unless args.last == ']'
        puts "rsh: [: отсутствует закрывающая скобка ']'"
        return 2
      end
      args = args[0...-1]
    end

    return 1 if args.empty?
    return args[0].empty? ? 1 : 0 if args.size == 1

    if args.size == 2
      op, val = args
      res = case op
            when '-z' then val.empty?
            when '-n' then !val.empty?
            when '-e' then File.exist?(val)
            when '-f' then File.file?(val)
            when '-d' then File.directory?(val)
            when '-r' then File.readable?(val)
            when '-w' then File.writable?(val)
            when '-x' then File.executable?(val)
            when '-s' then File.size?(val) ? true : false
            when '!'  then val.empty?
            else
              puts "rsh: test: неизвестный унарный оператор #{op}"
              return 2
            end
      return res ? 0 : 1
    end

    if args.size == 3
      left, op, right = args
      res = case op
            when '=', '==' then left == right
            when '!='      then left != right
            when '-eq'     then left.to_i == right.to_i
            when '-ne'     then left.to_i != right.to_i
            when '-gt'     then left.to_i > right.to_i
            when '-ge'     then left.to_i >= right.to_i
            when '-lt'     then left.to_i < right.to_i
            when '-le'     then left.to_i <= right.to_i
            else
              puts "rsh: test: неизвестный бинарный оператор #{op}"
              return 2
            end
      return res ? 0 : 1
    end

    puts "rsh: test: слишком много аргументов"
    2
  end

  def expand_globs(cmd_tokens)
    cmd_tokens.flat_map do |tok|
      if tok[:type] == :word && !tok[:quoted] && tok[:value] =~ /[*?\[]/
        pattern = tok[:value].start_with?('~') ? tok[:value].sub('~', Dir.home) : tok[:value]
        matches = Dir.glob(pattern).sort

        if matches.empty?
          [tok]
        else
          matches.map do |path|
            display = tok[:value].start_with?('~') ? path.sub(Dir.home, '~') : path
            { type: :word, value: display, quoted: false }
          end
        end
      else
        [tok]
      end
    end
  end

  def extract_redirections(cmd_tokens)
    spawn_opts = {}
    clean_args = []
    temp_ios = []
    i = 0

    while i < cmd_tokens.size
      tok = cmd_tokens[i]
      nxt = cmd_tokens[i + 1]

      if tok[:type] == :op
        case tok[:value]
        when '<'
          raise ArgumentError, 'ожидалось имя файла после <' unless nxt && nxt[:type] == :word
          spawn_opts[:in] = [nxt[:value], 'r']
          i += 2
        when '<<<'
          raise ArgumentError, 'ожидалась строка после <<<' unless nxt && nxt[:type] == :word
          io = build_string_input_io("#{nxt[:value]}\n")
          temp_ios << io
          spawn_opts[:in] = io
          i += 2
        when '<<', '<<-'
          raise ArgumentError, "ожидался разделитель после #{tok[:value]}" unless nxt && nxt[:type] == :word
          body = nxt[:heredoc_body].to_s
          io = build_string_input_io(body)
          temp_ios << io
          spawn_opts[:in] = io
          i += 2
        when '>'
          raise ArgumentError, 'ожидалось имя файла после >' unless nxt && nxt[:type] == :word
          spawn_opts[:out] = [nxt[:value], 'w', 0644]
          i += 2
        when '>>'
          raise ArgumentError, 'ожидалось имя файла после >>' unless nxt && nxt[:type] == :word
          spawn_opts[:out] = [nxt[:value], 'a', 0644]
          i += 2
        when '2>'
          raise ArgumentError, 'ожидалось имя файла после 2>' unless nxt && nxt[:type] == :word
          spawn_opts[:err] = [nxt[:value], 'w', 0644]
          i += 2
        when '2>>'
          raise ArgumentError, 'ожидалось имя файла после 2>>' unless nxt && nxt[:type] == :word
          spawn_opts[:err] = [nxt[:value], 'a', 0644]
          i += 2
        when '2>&1'
          spawn_opts[:err] = [:child, :out]
          i += 1
        else
          clean_args << tok[:value]
          i += 1
        end
      else
        clean_args << tok[:value]
        i += 1
      end
    end

    [clean_args, spawn_opts, temp_ios]
  end

  def extract_redirection_tokens(cmd_tokens)
    redir_tokens = []
    i = 0
    while i < cmd_tokens.size
      if op?(cmd_tokens[i], *REDIR_OPS)
        redir_tokens << cmd_tokens[i]
        if cmd_tokens[i][:value] != '2>&1' && cmd_tokens[i + 1]
          redir_tokens << cmd_tokens[i + 1]
          i += 2
        else
          i += 1
        end
      else
        i += 1
      end
    end
    redir_tokens
  end

  def load_history
    return unless File.exist?(HISTORY_FILE)

    lines = File.readlines(HISTORY_FILE, chomp: true).last(MAX_HISTORY)
    lines.each { |line| READER::HISTORY << line unless line.empty? }
  rescue SystemCallError => e
    puts "rsh: ошибка загрузки истории: #{e.message}"
  end

  def add_to_history(line)
    return if READER::HISTORY.length > 0 && READER::HISTORY[-1] == line

    READER::HISTORY << line
    READER::HISTORY.shift while READER::HISTORY.length > MAX_HISTORY
  end

  def save_history
    entries = READER::HISTORY.to_a.last(MAX_HISTORY)
    File.write(HISTORY_FILE, entries.join("\n") + (entries.empty? ? '' : "\n"))
  rescue SystemCallError => e
    puts "rsh: ошибка сохранения истории: #{e.message}"
  end

  def load_rc_file(path)
    return false unless File.exist?(path)

    execute_source(File.read(path))
    true
  rescue SystemCallError => e
    puts "rsh: ошибка чтения #{path}: #{e.message}"
    false
  end

  def setup_completion
    READER.completer_word_break_characters = " \t\n\"\\'`><=;|&{("
    READER.completion_append_character = ' '

    READER.completion_proc = proc do |input|
      line_before = READER.line_buffer || input

      if input.start_with?('${')
        prefix = input[2..]
        READER.completion_append_character = ''
        vars = ENV.keys + @local_vars.keys + %w[? @ # 0 1 2]
        vars.uniq.grep(/^#{Regexp.escape(prefix)}/i).map { |k| "${#{k}}" }

      elsif input.start_with?('$')
        prefix = input[1..]
        READER.completion_append_character = ' '
        vars = ENV.keys + @local_vars.keys + %w[? @ # 0 1 2]
        vars.uniq.grep(/^#{Regexp.escape(prefix)}/i).map { |k| "$#{k}" }

      elsif first_word_in_command?(line_before, input)
        READER.completion_append_character = ' '
        keywords = %w[if then elif else fi for in do done while function]
        candidates = BUILTINS + keywords + @functions.keys + @aliases.keys + executables_in_path + path_completions(input)
        candidates.uniq.grep(/^#{Regexp.escape(input)}/)

      else
        matches = path_completions(input)
        if matches.size == 1 && matches.first.end_with?('/')
          READER.completion_append_character = ''
        else
          READER.completion_append_character = ' '
        end
        matches
      end
    end
  end

  def first_word_in_command?(line_before, input)
    prefix = line_before.sub(/#{Regexp.escape(input)}\z/, '').strip
    prefix.empty? || prefix.end_with?('|', '&&', '||', ';', 'then', 'else', 'do', 'while', '{')
  end

  def executables_in_path
    ENV.fetch('PATH', '').split(File::PATH_SEPARATOR).flat_map do |dir|
      next [] unless Dir.exist?(dir)

      Dir.children(dir).select do |file|
        full_path = File.join(dir, file)
        File.file?(full_path) && File.executable?(full_path)
      end
    rescue SystemCallError
      []
    end
  end

  def path_completions(input)
    expanded = input.start_with?('~') ? input.sub('~', Dir.home) : input
    matches = Dir.glob("#{expanded}*")

    matches.map do |path|
      display = input.start_with?('~') ? path.sub(Dir.home, '~') : path
      File.directory?(path) ? "#{display}/" : display
    end
  end

  def reap_background_jobs
    @jobs.each do |id, job|
      job[:pids].reject! do |pid|
        Process.waitpid(pid, Process::WNOHANG)
      rescue Errno::ECHILD
        true
      end

      if job[:pids].empty?
        puts "\n[#{id}]+ Завершено\t#{job[:command]}"
        @jobs.delete(id)
      end
    end
    @next_job_id = 1 if @jobs.empty?
  end

  def parse_chain(tokens)
    chain = []
    current_tokens = []
    current_op = nil

    tokens.each do |token|
      if token[:type] == :op && %w[&& || ;].include?(token[:value])
        unless current_tokens.empty?
          chain << { operator: current_op, tokens: current_tokens }
          current_tokens = []
        end
        current_op = token[:value]
      else
        current_tokens << token
      end
    end

    chain << { operator: current_op, tokens: current_tokens } unless current_tokens.empty?
    chain
  end

  def split_pipes(tokens)
    commands = [[]]
    tokens.each do |token|
      if token[:type] == :op && token[:value] == '|'
        commands << []
      else
        commands.last << token
      end
    end
    commands.reject(&:empty?)
  end

  def expand_alias(cmd_tokens)
    return cmd_tokens if cmd_tokens.empty?

    first = cmd_tokens.first
    if first[:type] == :word && @aliases.key?(first[:value])
      alias_tokens = tokenize(@aliases[first[:value]])
      return alias_tokens + cmd_tokens[1..]
    end
    cmd_tokens
  rescue ArgumentError
    cmd_tokens
  end

  def extract_status_code(status)
    return status.exitstatus if status.exited?
    return 128 + status.termsig if status.signaled?

    1
  end

  def apply_inherited_block_redirs(spawn_opts)
    spawn_opts[:in] ||= $stdin
    spawn_opts[:out] ||= $stdout
    spawn_opts[:err] ||= $stderr
  end

  def run_single_command(cmd_tokens, background, raw_cmd)
    temp_ios = []
    begin
      clean_args, spawn_opts, temp_ios = extract_redirections(cmd_tokens)
    rescue ArgumentError => e
      puts "rsh: ошибка синтаксиса: #{e.message}"
      return 2
    end

    cmd = clean_args.first
    return 0 if cmd.nil?

    if assignment_command?(cmd_tokens)
      return handle_assignments(clean_args)
    end

    if @functions.key?(cmd)
      call_redirs = extract_redirection_tokens(cmd_tokens)
      return call_function(cmd, clean_args[1..], call_redirs)
    end

    case cmd
    when 'echo'
      return handle_echo(clean_args[1..], spawn_opts)
    when 'unset'
      return handle_unset(clean_args[1..])
    when 'read'
      return handle_read(clean_args[1..], spawn_opts)
    when 'true'
      return 0
    when 'false'
      return 1
    when 'return'
      if @func_depth <= 0
        puts 'rsh: return: допустимо только внутри функции'
        return 1
      end
      code = clean_args[1] ? clean_args[1].to_i : @last_exit_code
      raise ReturnFunc, code
    when 'break'
      if @loop_depth <= 0
        puts 'rsh: break: допустимо только внутри цикла'
        return 1
      end
      levels = clean_args[1] ? clean_args[1].to_i : 1
      raise BreakLoop, levels
    when 'continue'
      if @loop_depth <= 0
        puts 'rsh: continue: допустимо только внутри цикла'
        return 1
      end
      levels = clean_args[1] ? clean_args[1].to_i : 1
      raise ContinueLoop, levels
    when 'test'
      return handle_test(clean_args[1..], bracket_mode: false)
    when '['
      return handle_test(clean_args[1..], bracket_mode: true)
    when 'exit'
      exit(clean_args[1] ? clean_args[1].to_i : @last_exit_code)
    when 'cd'
      target = clean_args[1] || Dir.home
      begin
        Dir.chdir(target)
        return 0
      rescue Errno::ENOENT
        puts "rsh: cd: #{target}: Нет такого файла или каталога"
        return 1
      end
    when 'export'
      if clean_args[1]&.include?('=')
        key, val = clean_args[1].split('=', 2)
        @local_vars.delete(key)
        ENV[key] = val
        return 0
      elsif clean_args[1] && @local_vars.key?(clean_args[1])
        key = clean_args[1]
        ENV[key] = @local_vars.delete(key)
        return 0
      end
      return 1
    when 'alias'
      return handle_alias(clean_args[1..])
    when 'unalias'
      return handle_unalias(clean_args[1..])
    when 'source'
      target = clean_args[1] || RC_FILE
      unless load_rc_file(target)
        puts "rsh: source: #{target}: файл не найден"
        return 1
      end
      return 0
    when 'history'
      return handle_history(clean_args[1])
    when 'jobs'
      list_jobs
      return 0
    when 'fg'
      return bring_to_foreground(clean_args[1])
    end

    apply_inherited_block_redirs(spawn_opts)
    spawn_opts[:pgroup] = true if background

    begin
      pid = Process.spawn(*clean_args, spawn_opts)
      if background
        register_job([pid], raw_cmd)
        0
      else
        _, status = Process.wait2(pid)
        extract_status_code(status)
      end
    rescue Errno::ENOENT
      puts "rsh: команда не найдена: #{clean_args.first}"
      127
    rescue Errno::EACCES
      puts "rsh: #{clean_args.first}: Отказано в доступе"
      126
    rescue Interrupt
      130
    end
  ensure
    temp_ios.each { |io| io.close unless io.closed? }
  end

  def handle_echo(args, spawn_opts)
    no_newline = false
    if args.first == '-n'
      no_newline = true
      args = args[1..]
    end

    out_io = spawn_opts[:out].is_a?(Array) ? File.open(*spawn_opts[:out]) : $stdout
    text = args.join(' ')
    no_newline ? out_io.print(text) : out_io.puts(text)
    out_io.flush
    0
  ensure
    out_io.close if spawn_opts[:out].is_a?(Array) && out_io && !out_io.closed?
  end

  def handle_history(arg)
    if arg == '-c'
      READER::HISTORY.clear
      File.write(HISTORY_FILE, '')
      return 0
    end

    limit = arg ? arg.to_i : READER::HISTORY.length
    entries = READER::HISTORY.to_a
    start_idx = [entries.length - limit, 0].max

    entries[start_idx..].each_with_index do |cmd, idx|
      printf("%5d  %s\n", start_idx + idx + 1, cmd)
    end
    0
  end

  def handle_alias(args)
    if args.empty?
      @aliases.each { |k, v| puts "alias #{k}='#{v}'" }
      return 0
    end

    args.each do |arg|
      if arg.include?('=')
        name, val = arg.split('=', 2)
        @aliases[name] = val
      elsif @aliases.key?(arg)
        puts "alias #{arg}='#{@aliases[arg]}'"
      else
        puts "rsh: alias: #{arg}: не найден"
        return 1
      end
    end
    0
  end

  def handle_unalias(args)
    if args.empty?
      puts "rsh: unalias: укажите имя алиаса"
      return 1
    end

    args.each do |name|
      unless @aliases.delete(name)
        puts "rsh: unalias: #{name}: не найден"
        return 1
      end
    end
    0
  end

  def run_pipeline(commands, background, raw_cmd)
    pids = []
    prev_read = nil
    last_spawn_code = 0
    all_temp_ios = []

    commands.each_with_index do |cmd_tokens, idx|
      is_last = (idx == commands.size - 1)
      read_io, write_io = is_last ? [nil, nil] : IO.pipe

      begin
        clean_args, spawn_opts, temp_ios = extract_redirections(cmd_tokens)
        all_temp_ios.concat(temp_ios)
      rescue ArgumentError => e
        puts "rsh: ошибка синтаксиса: #{e.message}"
        prev_read&.close
        write_io&.close
        read_io&.close
        return 2
      end

      spawn_opts[:in] ||= prev_read if prev_read
      spawn_opts[:out] ||= write_io if write_io
      apply_inherited_block_redirs(spawn_opts)
      spawn_opts[:pgroup] = true if background

      begin
        pids << Process.spawn(*clean_args, spawn_opts)
        last_spawn_code = 0
      rescue Errno::ENOENT
        puts "rsh: команда не найдена: #{clean_args.first}"
        last_spawn_code = 127
      rescue Errno::EACCES
        puts "rsh: #{clean_args.first}: Отказано в доступе"
        last_spawn_code = 126
      end

      prev_read&.close
      write_io&.close
      prev_read = read_io
    end
    if background
      register_job(pids, raw_cmd)
      0
    else
      codes = pids.map do |pid|
        _, status = Process.wait2(pid)
        extract_status_code(status)
      rescue Errno::ECHILD
        1
      end
      codes.empty? ? last_spawn_code : codes.last
    end
  ensure
    all_temp_ios.each { |io| io.close unless io.closed? }
  end

  def register_job(pids, command)
    id = @next_job_id
    @next_job_id += 1
    @jobs[id] = { pids: pids, command: command }
    puts "[#{id}] #{pids.last}"
  end

  def list_jobs
    @jobs.each do |id, job|
      puts "[#{id}]  Выполняется\t#{job[:command]}"
    end
  end

  def bring_to_foreground(arg)
    if @jobs.empty?
      puts "rsh: fg: нет текущих задач"
      return 1
    end

    id = arg ? arg.delete('%').to_i : @jobs.keys.max
    job = @jobs.delete(id)

    unless job
      puts "rsh: fg: #{arg}: задача не найдена"
      return 1
    end

    puts job[:command]
    begin
      codes = job[:pids].map do |pid|
        _, status = Process.wait2(pid)
        extract_status_code(status)
      rescue Errno::ECHILD
        1
      end
      codes.last || 0
    rescue Interrupt
      job[:pids].each { |pid| Process.kill('INT', -pid) rescue nil }
      puts
      130
    end
  end
end

if ARGV.empty?
  RubyShell.new(interactive: true).run
elsif ARGV[0] == '-c'
  if ARGV[1].nil?
    warn 'rsh: -c: требуется аргумент с командой'
    exit 2
  end
  code = RubyShell.new(interactive: false).run_command_string(ARGV[1], ARGV[2..])
  exit(code)
else
  code = RubyShell.new(interactive: false).run_script(ARGV[0], ARGV[1..])
  exit(code)
end

