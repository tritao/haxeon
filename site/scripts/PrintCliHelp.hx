import cli.CliHelp;
import compiler.core.DynamicJson;

class PrintCliHelp {
	static function main() {
		final groups = CliHelp.commandGroups().map(group -> {
			final commands = group.commands.map(name -> {
				final help = CliHelp.command(name);
				if (help == null)
					throw new Exception('No help for $name');
				return {name: name, help: help};
			});
			return {title: group.title, commands: commands};
		});
		println(DynamicJson.stringify({overview: CliHelp.overview(), groups: groups}));
	}
}
