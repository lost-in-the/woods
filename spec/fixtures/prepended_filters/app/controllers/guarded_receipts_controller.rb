# frozen_string_literal: true

# An unconditional filter followed by an inactive conditional redeclaration:
# Rails keeps the unconditional declaration, and static AST inspection cannot
# prove which site ran, so file/line must be omitted rather than pointing to
# the inactive branch.
class GuardedReceiptsController < ApplicationController
  before_action :stamp_receipt
  before_action :load_receipt
  # rubocop:disable Lint/LiteralAsCondition, Style/IfUnlessModifier -- fixture tests inactive conditional branches
  prepend_before_action :stamp_receipt, only: :show if false
  if false
    prepend_before_action :load_receipt, only: :show
  end
  # rubocop:enable Lint/LiteralAsCondition, Style/IfUnlessModifier

  def index
    head(:ok)
  end

  def show
    head(:ok)
  end

  private

  def stamp_receipt
    @stamp = trace(:stamp_receipt)
  end

  def load_receipt
    @receipt = trace(:load_receipt)
  end
end
