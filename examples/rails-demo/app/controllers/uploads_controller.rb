class UploadsController < ApplicationController
  def index
    @uploads = Upload.order(created_at: :desc)
  end

  def show
    @upload = Upload.find(params[:id])
  end

  def new
    @upload = Upload.new
  end

  def create
    @upload = Upload.new(params.require(:upload).permit(:title, :file))
    if @upload.save
      redirect_to @upload
    else
      render :new, status: 422
    end
  end
end
