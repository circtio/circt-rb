# frozen_string_literal: true

module CIRCT
  module Typed
    # Domains describe hardware relationships. They do not insert
    # synchronizers, resample data or alter a simulator's clock schedule.
    class Domain
      attr_reader :owner, :name, :kind, :fields

      def initialize(owner, name, kind, fields)
        @owner, @name, @kind, @fields = owner, name.to_sym, kind.to_sym, fields.freeze
        freeze
      end

      def synchronous(suffix) = derive(suffix, :synchronous)
      def rational(suffix) = derive(suffix, :rational)
      def assert_synchronous(other) = check(other, :synchronous)
      def assert_rational(other) = check(other, :rational)

      private

      def derive(suffix, relationship)
        raise Error, 'Only ClockDomain supports derived clocks' unless kind == :ClockDomain
        owner.clock_domain(:"#{name}_#{suffix}", source: fields.fetch(:name), relationship: relationship)
      end

      def check(other, relation)
        allowed = relation == :synchronous ? %w[synchronous] : %w[synchronous rational]
        unless other.is_a?(Domain) && owner.equal?(other.owner) && kind == :ClockDomain &&
               other.kind == kind && fields.fetch(:source) == other.fields.fetch(:source) &&
               [self, other].all? { |d| allowed.include?(d.fields[:relationship]) }
          raise Error, "Expected #{relation} clock domains for #{name}"
        end
        true
      end
    end

    class Definition
      def domain(name, kind, **fields)
        raise Error, "Invalid domain #{name}" unless [name, kind, *fields.keys].all? { |s| s.to_s.match?(/\A[a-zA-Z_]\w*\z/) }
        @domains ||= {}
        raise Error, "Duplicate domain #{name}" if @domains.key?(name.to_sym)
        unless fields.values.all? { |v| v.is_a?(String) || v.is_a?(Integer) || v.equal?(true) || v.equal?(false) }
          raise Error, 'Domain fields must be string, integer or boolean properties'
        end
        @domains[name.to_sym] = Domain.new(self, name, kind, fields)
      end

      def clock_domain(id, source: id, relationship: :synchronous)
        raise Error, 'Invalid clock relationship' unless %i[synchronous rational].include?(relationship)
        domain(id, :ClockDomain, name: id.to_s, source: source.to_s, relationship: relationship.to_s)
      end

      def associate(signals, *domains)
        domains = domain_set(domains)
        list = signals.is_a?(Array) ? signals : [signals]
        list.each do |signal|
          id = owned(signal).id
          raise Error, 'Associate a port or wire' unless %i[input output wire].include?(@items[id][:op])
          bind_domains(id, domains)
        end
        signals
      end

      def domain_of(signal, kind = :ClockDomain)
        infer_domains.fetch(owned(signal).id).fetch(kind.to_sym) { raise Error, "Unknown domain #{kind} for #{signal.inspect}" }
      end

      def unsafe_domain_cast(signal, *domains)
        domains = domain_set(domains)
        result = add(owned(signal).type.passive, op: :domain_cast, arg: signal.id, domains: domains.map(&:name))
        bind_domains(result.id, domains)
        result
      end

      # This is a combinational mux. Switching clocks while either input
      # toggles can generate a glitch, just like a direct RTL mux.
      def domain_mux(select, t, f, *domains)
        inputs = [select, t, f].map { |s| unsafe_domain_cast(s, *domains) }
        data = mux(*inputs)
        result = wire(unique('domain_mux'), data.type, default: data)
        associate(result, *domains)
      end

      def domain_graph
        @domains.values.map do |dom|
          ids = @bindings&.filter_map do |id, entries|
            id if entries[dom.kind].equal?(dom) && @items[id][:op] != :domain_cast
          end
          {name: dom.name, class: dom.kind, fields: dom.fields.transform_values { |v| property(v) }, signals: ids || []}
        end
      end

      private

      def domain_set(domains)
        raise Error, 'Expected one or more domains' if domains.empty?
        domains.each do |d|
          raise Error, 'Expected a domain of this module' unless d.is_a?(Domain) && d.owner.equal?(self)
        end
        raise Error, 'Repeated domain kind' unless domains.map(&:kind).uniq.size == domains.size
        domains
      end

      def bind_domains(id, domains)
        bindings = ((@bindings ||= {})[id] ||= {})
        domains.each do |dom|
          if bindings.key?(dom.kind) && !bindings[dom.kind].equal?(dom)
            raise Error, "#{dom.kind} already associated with #{values[id].inspect}"
          end
          bindings[dom.kind] = dom
        end
      end

      # Infer local data dependencies even in a tool-free Ruby session.
      # Constants are polymorphic. Each memory port and child interface
      # is independent, so never merge all ports into one domain.
      def infer_domains
        groups = @items.each_index.to_a
        root = lambda do |id|
          until id == groups[id]
            groups[id] = groups[groups[id]]
            id = groups[id]
          end
          id
        end
        join = lambda do |id, deps|
          deps.compact.each do |arg|
            next if %i[literal instance memory].include?(@items[arg][:op])
            groups[root.call(arg)] = root.call(id)
          end
        end
        @items.each_with_index do |item, id|
          case item[:op]
          when :field, :index, :at, :node then join.call(id, [item[:arg], item[:by]])
          when :prim then join.call(id, item[:args])
          when :reg then join.call(id, [item[:clock], item[:reset], item[:init]])
          when :read, :write then join.call(id, [item[:clock], item[:addr], item[:enable], item[:data]])
          end
        end
        @drivers.each do |id, entries|
          next if @items[id][:op] == :instance
          entries.each { |_, guards, src| join.call(id, [src, *guards.map(&:first)]) }
        end
        resolved = Hash.new { |hash, key| hash[key] = {} }
        @bindings&.each do |id, entries|
          map = resolved[root.call(id)]
          entries.each do |kind, domain|
            previous = map[kind]
            if previous && !domain.equal?(previous)
              raise Error, "Illegal #{kind} domain crossing #{previous.name} to #{domain.name} at #{@items[id][:loc]&.join(':')}"
            end
            map[kind] = domain
          end
        end
        groups.map { |id| resolved[root.call(id)] }
      end
    end
  end
end
