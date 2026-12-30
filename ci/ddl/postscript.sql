-- Handwritten policy/objects are deliberately separate from generation.
CREATE VIEW moved.manual_view AS SELECT moved.echo(42) AS answer;
SELECT 1 / (answer IS NOT DISTINCT FROM 42)::integer FROM moved.manual_view;
