class AddLauncherSettingsToChannelWebWidgets < ActiveRecord::Migration[7.2]
  def change
    # Until a style is selected, existing sites keep their embedded launcher settings.
    add_column :channel_web_widgets, :launcher_style, :string
    add_column :channel_web_widgets, :launcher_title, :string
  end
end
